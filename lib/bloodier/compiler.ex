defmodule Bloodier.Compiler do
  @moduledoc false
  # Checks a module's Blood code, generates the glue and builds libraries and programs.
  #
  # `config`, made by `Bloodier.Config`, describes the module. The work happens in its
  # stage directory, which `Bloodier.Stage` fills.

  alias Bloodier.{
    Artifacts,
    Codegen,
    Config,
    Declarations,
    Diagnostic,
    Recursion,
    Signatures,
    Stage,
    Toolchain
  }

  @support Path.expand("../../native_support", __DIR__)
  @hardened ~w(-fstack-protector-strong -fvisibility=hidden -D_GNU_SOURCE -O2 -fPIC)
  @strict ~w(-std=gnu11 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2 -Wall -Wextra)

  @doc """
  Checks the sources and returns the NIF descriptions, leaving a workspace ready
  to `link/4`.
  """
  def prepare(config) do
    check!(config)
    config = Declarations.load(config)
    config = %{config | refs: Enum.map(config.refs, &Declarations.ref!(config, to_string(&1)))}
    {functions, decls} = Signatures.read(config)
    structs = Declarations.structs(config, decls)
    {blood, atoms} = Codegen.generate(functions, decls, structs, glue(config))
    Stage.add_glue(config, blood)
    lock!(config)
    Recursion.advise(config, functions)

    # A port may only answer with atoms the VM knows, so the module carries its own.
    atoms = Enum.map(atoms, &String.to_atom/1)
    if config.port, do: Enum.map(functions, &Map.put(&1, :atoms, atoms)), else: functions
  end

  defp glue(config) do
    paths =
      case config.source do
        {:inline, _} -> {"user/src/#{config.package}.blood", config.file}
        {:crate, path} -> {"user/", Path.relative_to_cwd(path) <> "/"}
      end

    %{
      module: Atom.to_string(config.module),
      name: config.name,
      prefix: config.prefix,
      port?: config.port != nil,
      slow?: slow_calls?(config),
      paths: paths
    }
  end

  @doc "Builds one artifact, `:nif`, `:port` or `:static`, for `target` at `out`."
  def link(config, target, kind, out) do
    dir = Path.join(config.stage, "out/#{target}/#{kind}")
    File.mkdir_p!(dir)
    archive = Path.join(dir, "libglue.a")
    Stage.name_glue(config, kind)
    build_blood!(config, target, kind, archive)

    cc = cc(target)
    {objects, libs} = c_sources(config, target, dir, cc)
    objects = objects ++ limits(config, target, kind, dir, cc)

    if kind == :static do
      File.cp!(archive, out)
      if objects != [], do: cmd!(ar(target), ["rs", out | objects])
    else
      inputs = entry(config, target, kind) ++ objects ++ [archive]
      cmd!(cc, inputs ++ libs ++ link_flags(target, kind) ++ ["-o", out])
    end

    out
  end

  @doc "Builds a whole Blood program at `out`."
  def program(config, out) do
    check!(config)
    caps!(config)
    entry = if config.program == :main, do: "#{config.package}.main", else: config.program
    env = [{"BLOOD_CPU", Toolchain.cpu(config)}]
    blood!(config, ["build", entry, "--release", "-o", Path.expand(out)], env)
  end

  @port_code Map.new(~w(launcher.c sandbox.c bly_sandbox.h), fn name ->
               path = Path.join([@support, "port", name])
               @external_resource path
               {name, File.read!(path)}
             end)
  @launcher_code Map.take(@port_code, ~w(launcher.c bly_sandbox.h))
  @sandbox_code Map.take(@port_code, ~w(sandbox.c bly_sandbox.h))

  @doc """
  The name of the launcher in `dir`, built if it is not there. It starts the programs of
  `Bloodier.Program` and the ones behind ports, and ends them.
  """
  def launcher(dir, target) do
    # A checkout can be shared by several systems, as with a container.
    name = "bloodier_launcher-" <> Config.key({@launcher_code, target})
    out = Path.join(dir, name)

    # Modules compile side by side, and any of them may be first.
    if not File.exists?(out),
      do:
        Artifacts.put(out, fn tmp ->
          source = Path.join(@support, "port/launcher.c")

          link =
            if target =~ "linux",
              do: ~w(-pie -Wl,-z,relro,-z,now -Wl,-z,noexecstack),
              else: ~w(-mmacosx-version-min=15.0)

          cmd!(cc(target), @hardened ++ strict() ++ [source | link] ++ ["-o", tmp])
        end)

    name
  end

  @doc """
  Runs the module's Blood tests. Returns `{:ok, [{name, :ok | {:error, output}}]}`, or
  `{:error, output}` if the code does not compile.
  """
  def run_tests(config) do
    case Toolchain.blood_json!(config.stage, ["test", config.package]) do
      %{"refusals" => [_ | _] = refusals} ->
        {:error, Enum.map_join(refusals, "\n", &Diagnostic.clean(&1["why"], config))}

      %{"choices" => tests} ->
        {:ok, Enum.map(tests, &{&1["name"], test_result(&1, config)})}
    end
  end

  defp test_result(%{"observation" => %{"stop" => "Complete"}}, _), do: :ok

  defp test_result(%{"observation" => nil, "refusal" => why}, config),
    do: {:error, Diagnostic.clean(why, config)}

  defp test_result(%{"observation" => seen}, config) do
    # The backtrace is of the test program, with no names in it.
    [detail | _] = String.split(seen["detail"], "\nbacktrace:")
    printed = Enum.reject([seen["stdout"], seen["stderr"]], &(&1 == ""))
    seed = if seen["seed"], do: ["with seed #{seen["seed"]}"], else: []
    text = Enum.map_join([detail | seed ++ printed], "\n", &String.trim/1)
    {:error, Diagnostic.clean(text, config)}
  end

  # -- Blood ----------------------------------------------------------------

  # C code is outside what Blood can check, so a crate that declares any must be let in by name.
  defp check!(config) do
    Stage.write(config)

    if :ffi not in config.allow and
         Enum.any?(Stage.manifests(config), &(Stage.words(&1) =~ ~r/ffi/i)) do
      Diagnostic.error!(
        config,
        :not_allowed,
        "this crate uses C code, which can do anything",
        fix: "add `allow: [:ffi]` to `use Bloodier` if you trust it"
      )
    end

    lock!(config)
    blood!(config, ["check", "--all-errors", config.package])
  end

  # Blood holds a program to the `caps:` in its package.blood, and `allow:` has to cover those.
  @caps %{
    "Fs" => [:fs],
    "Net" => [:net],
    "Process" => [:process],
    "Env" => [:env],
    "Clock" => [:clock],
    "Random" => [:random],
    "Scheduler" => [:threads],
    "Db" => [:fs, :net],
    "Stdio" => [],
    "Tty" => []
  }

  defp caps!(%{source: {:crate, path}} = config) do
    text = Stage.without_comments(Path.join(config.stage, "user/package.blood"))
    # Those of dependencies come after `deps:`, inside their own braces.
    own = Regex.replace(~r/\b(?:Dep|Grant)\s*\{[^{}]*\}/s, text, "")

    case Regex.run(~r/\bcaps:\s*\[([^\]]*)\]/s, own) do
      nil ->
        Diagnostic.error!(
          config,
          :not_allowed,
          "the package.blood in #{Path.relative_to_cwd(path)} has no `caps:`, so the program may do anything",
          fix: "add `caps: [.Stdio]` to it, with any others the program needs"
        )

      [_, caps] ->
        needed = for [_, cap] <- Regex.scan(~r/\.(\w+)/, caps), do: Map.get(@caps, cap, [cap])

        case Enum.uniq(List.flatten(needed)) -- config.allow do
          [] ->
            :ok

          missing ->
            Diagnostic.error!(
              config,
              :not_allowed,
              "the package.blood of this program asks for #{Enum.map_join(missing, ", ", &inspect/1)}, which this module does not allow",
              fix:
                "add `allow: #{inspect(Enum.uniq(config.allow ++ missing))}` to `use Bloodier.Program` if that is intended"
            )
        end
    end
  end

  # The package.blood of inline code is made from `allow:`.
  defp caps!(_), do: :ok

  defp lock!(config),
    do: if(Stage.official(config.deps) != [], do: blood!(config, ["pkg", "lock"]))

  defp blood!(config, args, env \\ []) do
    case Toolchain.run_blood(config.stage, args, env) do
      {_, 0} -> :ok
      {out, _} -> config |> Diagnostic.parse(out) |> Diagnostic.raise!()
    end
  end

  # Blood compiles the user's code and the glue into one archive.
  defp build_blood!(config, target, kind, archive) do
    host? = target == Toolchain.host()
    spec = Toolchain.target!(target)

    if not host? do
      if spec.zig == nil, do: raise("#{target} can only be built on #{target}")
      Stage.add_llvm_ar(config)
    end

    args =
      ["build", Codegen.glue_package(), "--release", "--emit", "staticlib"] ++
        if(kind == :static, do: ["--rt-prefix", config.prefix], else: []) ++
        ["-o", archive] ++
        if(host?, do: [], else: ["--target", spec.blood])

    path = Path.join(config.stage, "bin") <> ":" <> System.get_env("PATH", "")

    env =
      if(host?, do: [], else: [{"PATH", path}]) ++
        [{"BLOOD_CPU", Toolchain.cpu(config)}]

    case Toolchain.run_blood(config.stage, args, env) do
      {_, 0} -> :ok
      {out, _} -> build_failed!(config, Diagnostic.parse(config, out))
    end
  end

  # The user's code has passed `blood check` by now. With `refs:`, what can still
  # fail is sharing a value between processes.
  defp build_failed!(%{refs: refs} = config, [first | _] = list) do
    # Only the generated function's name says which type this is about.
    name =
      refs
      |> Enum.map(&to_string/1)
      |> Enum.find(fn name ->
        Enum.any?(
          [name, "#{config.package}.#{name}"],
          &(first.message =~ "_#{Codegen.ref_id(&1)}`")
        )
      end)

    # About something else, so there is nothing to add.
    if name == nil, do: Diagnostic.raise!(list)

    why =
      first.message
      |> String.replace(~r/ \(in `ref_\w+`\)/, "")
      |> String.replace("`T0`", "`#{name}`")

    Diagnostic.error!(
      config,
      :unsupported_ref,
      "#{name} is in `refs:`, but processes cannot share it: #{why}",
      at: {:type, name},
      fix:
        "keep only owned, thread-safe data in it: numbers, strings, `Vec`, `Map`, and structs of these. Borrowed slices, functions, cells and linear types cannot be shared"
    )
  end

  # -- C --------------------------------------------------------------------

  # Blood leaves a package's C out of the static library, so it is built here, with the
  # settings from each package.blood. `allow: [:ffi]` was checked before this.
  # The manifest is searched as text, so this must not rely on `check!` having understood it.
  defp c_sources(config, target, dir, cc) do
    if :ffi in config.allow, do: compile_c(config, target, dir, cc), else: {[], []}
  end

  defp compile_c(config, target, dir, cc) do
    os = if target =~ "macos", do: "macos", else: "linux"

    found =
      for manifest <- Stage.manifests(config),
          text = Stage.without_comments(manifest),
          key <- ["common", os],
          [_, link] <- Regex.scan(~r/\b#{key}:\s*(?:ffi\.)?Link\s*\{([^}]*)\}/s, text) do
        root = Path.dirname(manifest)
        list = &strings(link, &1)
        includes = Enum.flat_map(list.("include_dirs"), &["-I", Path.join(root, &1)])

        objects =
          for file <- list.("c_sources") do
            object = Path.join(dir, "c_#{:erlang.phash2({root, file})}.o")
            flags = @hardened ++ list.("c_flags") ++ includes
            cmd!(cc, flags ++ ["-c", Path.join(root, file), "-o", object])
            object
          end

        libs =
          Enum.map(list.("lib_dirs"), &"-L#{Path.expand(&1, root)}") ++
            Enum.map(list.("libs"), &"-l#{&1}") ++
            Enum.flat_map(list.("frameworks"), &["-framework", &1]) ++ list.("ld_flags")

        {objects, libs}
      end

    {Enum.flat_map(found, &elem(&1, 0)), Enum.flat_map(found, &elem(&1, 1))}
  end

  defp strings(text, key) do
    case Regex.run(~r/\b#{key}:\s*\[([^\]]*)\]/s, text) do
      [_, items] -> ~r/"([^"]*)"/ |> Regex.scan(items) |> Enum.map(&List.last/1)
      nil -> []
    end
  end

  # What a program behind a port may do is limited by the system, in C.
  defp limits(config, target, :port, dir, cc) do
    source = Path.join(@support, "port/sandbox.c")
    run = "-DBLY_MAIN=#{config.prefix}_main"
    oldest = if target =~ "macos", do: ["-mmacosx-version-min=15.0"], else: []
    args = @hardened ++ strict() ++ oldest ++ [run, "-c", source]

    # It is the same for every build of a module, so an edit need not wait for it.
    object = Path.join(dir, "sandbox-#{Config.key({@sandbox_code, cc, args})}.o")

    if not File.exists?(object),
      do: Artifacts.put(object, &cmd!(cc, args ++ ["-o", &1]))

    [object]
  end

  defp limits(_, _, _, _, _), do: []

  # Has the linker take the library's table out of the archive, though nothing here refers to it.
  defp entry(_, _, :port), do: []

  defp entry(_, target, :nif),
    do: ["-Wl,-u,#{if target =~ "macos", do: "_"}nif_init"]

  @doc "Whether functions report that they hold a scheduler for too long."
  def slow_calls?(config),
    do:
      not config.release? and config.port == nil and
        Application.get_env(:bloodier, :warn_slow_calls, Mix.env() in [:dev, :test])

  defp link_flags("aarch64-macos", :port), do: ~w(-Wl,-dead_strip -mmacosx-version-min=15.0)

  defp link_flags("aarch64-macos", :nif),
    do:
      ~w(-bundle -undefined dynamic_lookup -Wl,-exported_symbol,_nif_init -mmacosx-version-min=15.0)

  defp link_flags(_, kind) do
    own =
      if kind == :port,
        do: ["-pie", "-Wl,--as-needed"],
        else: ["-shared", "-Wl,--version-script=#{Path.join(@support, "exports.map")}"]

    own ++ ~w(-Wl,-z,relro,-z,now -Wl,-z,noexecstack -Wl,--gc-sections -lm -lpthread -ldl)
  end

  # The host's own compiler, or zig for any other platform.
  defp cc(target) do
    if target == Toolchain.host(),
      do: [System.get_env("CC") || "cc"],
      else: [Toolchain.zig(), "cc", "-target", Toolchain.target!(target).zig]
  end

  defp ar(target),
    do: if(target == Toolchain.host(), do: ["ar"], else: [Toolchain.zig(), "ar"])

  # A newer compiler has new warnings, which must not stop anyone else's build.
  defp strict do
    ours? = Config.project?() and Mix.Project.config()[:app] == :bloodier
    if ours?, do: @strict ++ ["-Werror"], else: @strict
  end

  defp cmd!([cmd | args], more) do
    case System.cmd(cmd, args ++ more, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, status} -> raise "#{Path.basename(cmd)} exited with #{status}:\n#{out}"
    end
  rescue
    e in ErlangError ->
      reraise """
              Bloodier needs a C compiler, and `#{cmd}` cannot be started (#{inspect(e.original)}).

              Debian and Ubuntu:  apt-get install gcc clang lld
              Alpine:             apk add gcc musl-dev clang lld
              macOS:              xcode-select --install
              or set CC to the path of one.
              """,
              __STACKTRACE__
  end
end
