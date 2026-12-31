defmodule Bloodier.Stage do
  @moduledoc false
  # Lays out a module's code as a Blood workspace, in a directory of its own:
  #
  #   * `user/` - the module's code, or a copy of its crate.
  #   * `refs/` - the package behind `bloodier.Ref`, when `refs:` is set.
  #   * `erl_dist/` - a package that comes with Bloodier, when `deps:` names it.
  #   * `glue/` - what Bloodier generates. It joins last, once the rest is checked.

  alias Bloodier.{Codegen, Toolchain}

  @refs Path.expand("../../native_support/refs.blood", __DIR__)
  @glue Path.expand("../../native_support/glue", __DIR__)
  # What the generated code says when it uses a file that not every module needs.
  @services %{"nif_refs" => ~r/\bRefs\b/, "tasks" => ~r/\bTasks\b/}
  @refs_dep ~s|Dep { name: "bloodier" }|

  @packages Path.expand("../../blood", __DIR__)
  @own ["erl_dist"]

  @doc "The packages in `deps:` that Blood has to download, since Bloodier does not bring them."
  def official(deps), do: deps -- @own

  @doc "The files of a package that comes with Bloodier, and what is in them."
  def package(name) do
    path = Path.join(@packages, name)

    for file <- [
          Path.join(path, "package.blood") | Path.wildcard(Path.join(path, "src/**/*.blood"))
        ],
        do: {Path.join(name, Path.relative_to(file, path)), File.read!(file)}
  end

  @doc "Writes the user's code."
  def write(config) do
    workspace(config, [])

    if refs?(config) do
      put(config, "refs/package.blood", ~s|Package { name: "bloodier", src: "src" }\n|)
      put(config, "refs/src/bloodier.blood", File.read!(@refs))
    end

    for name <- own(config), {file, text} <- package(name), do: put(config, file, text)

    case config.source do
      {:inline, chunks} ->
        deps = Enum.join(deps(config), ", ")

        put(
          config,
          "user/package.blood",
          ~s|Package { name: "#{config.package}", src: "src", deps: [#{deps}]#{caps(config)} }\n|
        )

        put(config, "user/src/#{config.package}.blood", inline(config.package, chunks))

      {:crate, path} ->
        File.rm_rf!(Path.join(config.stage, "user"))

        for file <- crate_files(path) do
          relative = Path.relative_to(file, path)
          text = File.read!(file)
          text = if relative == "package.blood", do: with_refs(config, text), else: text
          put(config, Path.join("user", relative), text)
        end
    end
  end

  @doc "Writes the generated code. An old copy must not be checked against new code."
  def add_glue(config, blood) do
    deps = Enum.join([~s|Dep { name: "#{config.package}" }| | deps(config)], ", ")

    put(config, "glue/package.blood", """
    Package {
        name: "#{Codegen.glue_package()}"
        src: "src"
        deps: [#{deps}]
        ffi: Ffi { symbols: [#{Enum.map_join(symbols(config), ", ", &inspect/1)}] }
    }
    """)

    put(config, "glue/src/glue.blood", blood)
    put(config, "glue/src/glue.blood.plain", blood)
    side = if config.port, do: ["port"], else: ["nif", "nif_refs", "tasks"]

    used =
      Enum.filter(["terms" | side], &(&1 not in ["nif_refs", "tasks"] or blood =~ @services[&1]))

    for name <- ["nif", "nif_refs", "tasks", "port", "terms"] do
      file = "glue/src/#{name}.blood"

      if name in used,
        do: put(config, file, File.read!(Path.join(@glue, "#{name}.blood"))),
        else: File.rm(Path.join(config.stage, file))
    end

    workspace(config, ["glue"])
  end

  # The C functions the glue calls or is called by: Erlang's own, and few of the system's.
  defp symbols(config) do
    ~w(malloc free memcpy strlen write @indirect) ++
      ["#{config.prefix}_*", "#{config.name}_nif_init"] ++
      if config.port,
        do: ~w(read _exit fcntl bly_sandbox_after_load blood_last_trap_*),
        else: ~w(nif_init enif_* dladdr dlopen clock_gettime pthread_* blood_last_trap_*)
  end

  @doc """
  Names what the library has for others to find. Archives of several modules can meet in one
  VM, so there each has names of its own, for itself and for Blood's runtime.
  """
  def name_glue(config, kind) do
    path = "glue/src/glue.blood"
    plain = File.read!(Path.join(config.stage, path <> ".plain"))

    own =
      plain
      |> String.replace("\"blood_last_trap_", "\"#{config.prefix}_last_trap_")
      |> String.replace("\"nif_init\"", "\"#{config.name}_nif_init\"")

    put(config, path, if(kind == :static, do: own, else: plain))
  end

  @doc "Blood wants `llvm-ar` to build for other platforms, and zig has one."
  def add_llvm_ar(config) do
    put(config, "bin/llvm-ar", "#!/bin/sh\nexec \"#{Toolchain.zig()}\" ar \"$@\"\n")
    File.chmod!(Path.join(config.stage, "bin/llvm-ar"), 0o755)
  end

  @doc "The package.blood files of the user's code."
  def manifests(config), do: Path.wildcard(Path.join(config.stage, "user/**/package.blood"))

  @doc "A manifest without its comments, which must not hide anything or count as text."
  def without_comments(manifest), do: strip(manifest, fn s -> s end)

  @doc "What a manifest says outside of comments and strings."
  def words(manifest), do: strip(manifest, fn _ -> "\"\"" end)

  defp strip(manifest, string) do
    Regex.replace(~r/"(?:\\.|[^"\\])*"|\/\/[^\n]*/s, File.read!(manifest), fn
      "/" <> _ -> " "
      s -> string.(s)
    end)
  end

  @doc "Every file of a crate, since a package can come with C sources."
  def crate_files(path) do
    path
    |> Path.join("**/*")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.sort()
  end

  defp refs?(config), do: config.refs != []

  defp own(config), do: Enum.filter(@own, &(&1 in config.deps))

  defp workspace(config, more) do
    members = ["user"] ++ if(refs?(config), do: ["refs"], else: []) ++ own(config) ++ more
    members = Enum.map_join(members, ", ", &inspect/1)
    put(config, "workspace.blood", "Workspace { members: [#{members}] }\n")
  end

  defp deps(config) do
    if(refs?(config), do: [@refs_dep], else: []) ++
      Enum.map(own(config), &~s|Dep { name: "#{&1}" }|) ++
      Enum.map(official(config.deps), &~s|Dep { name: "#{&1}", source: .Blood }|)
  end

  # `bloodier.Ref` comes from Bloodier, so a crate need not list it.
  defp with_refs(config, manifest) do
    cond do
      not refs?(config) ->
        manifest

      manifest =~ ~r/\bdeps:\s*\[/ ->
        Regex.replace(~r/\bdeps:\s*\[/, manifest, "\\0#{@refs_dep}, ", global: false)

      true ->
        Regex.replace(~r/\bPackage\s*\{/, manifest, "\\0 deps: [#{@refs_dep}], ", global: false)
    end
  end

  # A program provides its own services, so here the compiler enforces `allow:`.
  defp caps(%{program: _, allow: allow}) do
    names = %{threads: "Scheduler"}
    allowed = Enum.uniq([:stdio | allow -- [:ffi]])

    ", caps: [#{Enum.map_join(allowed, ", ", &".#{names[&1] || Macro.camelize(to_string(&1))}")}]"
  end

  defp caps(_), do: ""

  # Every line keeps the number it has in the .ex file, so Blood's own line
  # numbers, in compile errors and in traps, are already right.
  defp inline(package, chunks) do
    {text, _} =
      Enum.reduce(chunks, {"namespace #{package}\n", 2}, fn {line, code, _}, {acc, at} ->
        code = String.trim_trailing(code, "\n") <> "\n"
        pad = max(line - at, 0)
        lines = code |> String.graphemes() |> Enum.count(&(&1 == "\n"))
        {acc <> String.duplicate("\n", pad) <> code, at + pad + lines}
      end)

    text
  end

  # A file that did not change keeps its time, so Blood can reuse its work.
  defp put(config, path, content) do
    path = Path.join(config.stage, path)

    if File.read(path) != {:ok, content} do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end
  end
end
