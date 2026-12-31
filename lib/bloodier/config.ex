defmodule Bloodier.Config do
  @moduledoc false
  # Checks the options of `use Bloodier` and collects all that a build needs to know.

  alias Bloodier.{Diagnostic, Signatures, Stage}

  @options [
    :otp_app,
    :crate,
    :allow,
    :max_steps,
    :nifs,
    :structs,
    :refs,
    :state,
    :deps,
    :port,
    :precompiled
  ]

  # Part of every manifest. Raise it when a library built before would not work with this
  # version any more: when `__functions__/1`, the port protocol or the files change shape.
  # Prebuilt libraries of older versions are then built again from source.
  @abi 1

  # Part of the name of every library built here: it is built again when what builds it
  # has changed.
  @builders ["{codegen,compiler,declarations,signatures,stage,type}.ex", "codegen/*.ex"]
            |> Enum.map(&Path.join(__DIR__, &1))
            |> Kernel.++([
              Path.join(__DIR__, "../../native_support/**/*.*"),
              Path.join(__DIR__, "../../blood/**/*.blood")
            ])
            |> Enum.flat_map(&Path.wildcard/1)
            |> Enum.sort()
  for path <- @builders, do: @external_resource(path)
  @builders_hash @builders |> Enum.map(&File.read!/1) |> :erlang.md5()
  def builders_hash, do: @builders_hash

  @doc "The configuration of the module being compiled, from its options and `~B` code."
  def new(env, opts, code) do
    fail = failer(env)
    known!(Keyword.keys(opts), @options, "option", fail)
    otp_app!(opts[:otp_app], fail)
    allow = opts[:allow] || []
    known!(allow, Signatures.capabilities(), "capability", fail)
    refs = refs(opts[:refs] || [], fail)
    port = port(opts[:port], fail)

    if port && refs != [],
      do:
        fail.(
          "`refs:` does not work with `port:`, because a process cannot tell when Elixir drops a reference",
          "to keep one value in each process, use `state:`. Otherwise keep this module a NIF"
        )

    state = state(opts[:state], port, fail)

    {source, package} = source(opts[:crate], Enum.reverse(code), fail)

    if opts[:crate] && opts[:deps],
      do: fail.("`deps:` is for inline code only", "list them in the package.blood of the crate")

    name =
      env.module
      |> Module.split()
      |> Enum.join("_")
      |> Macro.underscore()
      |> String.replace("/", "_")

    config = %{
      module: env.module,
      name: name,
      # Hides this copy of the Blood runtime from every other one. Blood allows 32 characters.
      prefix: "bly_" <> String.slice(hash(name), 0, 12),
      otp_app: opts[:otp_app],
      package: package,
      source: source,
      file: Path.relative_to_cwd(env.file),
      line: env.line,
      allow: allow,
      nifs: nifs(opts[:nifs] || [], fail),
      structs: opts[:structs] || [],
      # The state is kept in the same way as the values of `refs:`.
      refs: if(state, do: [state], else: refs),
      state: state,
      deps: opts[:deps] || [],
      port: port,
      max_steps: steps(opts[:max_steps], fail),
      precompiled: precompiled(opts[:precompiled], fail),
      release?: false,
      stage: Path.join(stages(), name)
    }

    config |> place() |> Map.put(:source_hash, source_hash(config))
  end

  @doc "A function that raises a compile error, with a fix, at the module being compiled."
  def failer(env) do
    where = %{file: Path.relative_to_cwd(env.file), line: env.line}
    &Diagnostic.error!(where, :bad_option, &1, fix: &2)
  end

  @doc "Checks `otp_app:`, which says where the library will be when the module runs."
  def otp_app!(app, fail) do
    own = Mix.Project.config()[:app]

    cond do
      # In a script or a notebook there is no application, and `cache/1` has the library.
      own in [nil, app] and (app != nil or own == nil) ->
        :ok

      app == nil ->
        fail.(
          "`otp_app:` is missing",
          "write `otp_app: #{inspect(own)}`, which is the `app:` in your mix.exs"
        )

      true ->
        fail.(
          "`otp_app: #{inspect(app)}` is not this application, so the library would not be found",
          "write `otp_app: #{inspect(own)}`, which is the `app:` in your mix.exs"
        )
    end
  end

  @doc "Adds `dir`: where the library goes, unless that is the application's own `priv/native`."
  def place(config),
    do: Map.put(config, :dir, if(project?(), do: nil, else: cache("native")))

  @doc "Whether an application is being compiled, and not a script or a notebook."
  def project?, do: Mix.Project.config()[:app] != nil

  @doc "The folder with a workspace for each module."
  def stages,
    do: if(project?(), do: Path.join(Mix.Project.build_path(), "bloodier"), else: cache("stage"))

  defp cache(name), do: Path.join(:filename.basedir(:user_cache, "bloodier"), name)

  @doc "Refuses the first of `given` that is not in `known`."
  def known!(given, known, what, fail) do
    with [unknown | _] <- given -- known do
      best = Diagnostic.similar(unknown, known)
      guess = if best, do: "did you mean #{inspect(best)}? ", else: ""
      fail.("unknown #{what} #{inspect(unknown)}", "#{guess}Use some of #{inspect(known)}")
    end
  end

  @doc "The files a module has to be compiled again for."
  def external(%{source: {:crate, path}}), do: Stage.crate_files(path)
  def external(_), do: []

  def hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  @doc "The hash of a term, short enough for a file name."
  def key(term),
    do: term |> :erlang.term_to_binary([:deterministic]) |> hash() |> String.slice(0, 12)

  defp refs(refs, fail) do
    if is_list(refs) and Enum.all?(refs, &(is_binary(&1) or (is_atom(&1) and &1 != nil))),
      do: refs,
      else:
        fail.(
          "`refs:` must be a list of type names, got: #{inspect(refs)}",
          "write it as in `refs: [:Table, \"regex.Matcher\"]`"
        )
  end

  defp nifs(nifs, fail) do
    if not Keyword.keyword?(nifs),
      do:
        fail.(
          "`nifs:` cannot be #{inspect(nifs)}",
          "list options per function, as in `nifs: [spin: [schedule: :dirty_cpu]]`"
        )

    for {name, opts} <- nifs do
      if not Keyword.keyword?(opts),
        do:
          fail.(
            "`nifs:` has #{inspect(opts)} for #{name}",
            "write options, as in `nifs: [#{name}: [schedule: :dirty_cpu]]`"
          )

      known!(Keyword.keys(opts), [:schedule, :max_steps], "option for #{name} in `nifs:`:", fail)
      steps(opts[:max_steps], fail)
    end

    nifs
  end

  defp steps(n, _) when n == nil or (is_integer(n) and n > 0), do: n

  defp steps(other, fail),
    do: fail.("`max_steps:` cannot be #{inspect(other)}", "use a whole number above 0")

  defp precompiled(off, _) when off in [nil, false], do: nil
  defp precompiled(:bundled, _), do: :bundled

  defp precompiled(opts, fail) do
    keys = if is_list(opts) and opts != [] and Keyword.keyword?(opts), do: Keyword.keys(opts)
    if keys, do: known!(keys, [:base_url, :format], "`precompiled:` option", fail)

    if is_nil(keys) or not is_binary(opts[:base_url]),
      do:
        fail.(
          "`precompiled:` cannot be #{inspect(opts)}",
          "use `:bundled` for libraries inside the package, or `[base_url: \"https://..\"]` for ones to download"
        )

    opts
  end

  defp state(nil, _, _), do: nil

  defp state(_, nil, fail),
    do:
      fail.(
        "`state:` is for modules with `port:`",
        "add `port: true`, or use `refs:` to keep values in a NIF"
      )

  defp state(name, _, _) when is_binary(name) or (is_atom(name) and not is_boolean(name)),
    do: name

  defp state(other, _, fail),
    do: fail.("`state:` cannot be #{inspect(other)}", "name one type, as in `state: :Index`")

  defp port(off, _) when off in [nil, false], do: nil
  defp port(true, _), do: []

  defp port(opts, fail) when is_list(opts) do
    known!(Keyword.keys(opts), Bloodier.Port.options(), "`port:` option", fail)
    opts
  end

  defp port(other, fail),
    do: fail.("`port:` cannot be #{inspect(other)}", "use `port: true`, or `port: [size: 4]`")

  defp source(nil, [], fail),
    do:
      fail.(
        "this module has no Blood code",
        "write it in a ~B sigil, or point `crate:` at a Blood package"
      )

  defp source(nil, chunks, _), do: {{:inline, chunks}, "native"}

  defp source(crate, [], fail) do
    with {:ok, text} <- File.read(Path.join(crate, "package.blood")),
         [_, name] <- Regex.run(~r/name:\s*"([^"]+)"/, text) do
      {{:crate, Path.expand(crate)}, name}
    else
      _ ->
        fail.(
          "no package.blood with a name in #{crate}",
          "create one there: `Package { name: \"my_crate\", src: \"src\" }`"
        )
    end
  end

  defp source(_, _, fail),
    do:
      fail.(
        "this module has both ~B and `crate:`",
        "move the ~B code into the crate, or drop `crate:`"
      )

  # What the binary depends on, and nothing about the machine that built it.
  defp source_hash(config) do
    source =
      case config.source do
        {:inline, chunks} ->
          Enum.map(chunks, &elem(&1, 1))

        {:crate, path} ->
          for f <- Stage.crate_files(path), do: {Path.relative_to(f, path), File.read!(f)}
      end

    options =
      Map.take(config, [:module, :allow, :nifs, :structs, :refs, :state, :deps, :max_steps])

    {@abi, source, options, config.port != nil}
    |> :erlang.term_to_binary([:deterministic])
    |> hash()
  end
end
