defmodule Mix.Tasks.Bloodier.Package do
  @shortdoc "Builds precompiled libraries for a Bloodier module"
  @moduledoc """
  Builds precompiled libraries and writes the manifest that locks them.

      mix bloodier.package MyApp.Native --targets x86_64-linux-gnu,aarch64-macos --formats tar_gz,static

  ## Options

    * `--targets` - comma separated, or `all`. Default: this machine. Linux targets
      build from any machine with `zig` on `PATH`. macOS needs a Mac.
    * `--formats` - any of:
        * `tar_gz` - one compressed library, the default
        * `so` - the bare library
        * `static` - an archive for linking into a custom Erlang VM. Its entry
          point is `<name>_nif_init`. For Linux this needs `llvm-objcopy`.
    * `--output` - where files go. Default `artifacts`.
    * `--bundle` - write to `priv/bloodier` instead, to ship inside the Hex
      package. Use with `precompiled: :bundled`.

  The manifest, `priv/bloodier/<name>.manifest`, goes in your package's `:files`.
  Running the task again for other targets adds to it, as long as the source is
  unchanged. After a change it starts anew, and names the targets that have to be built again.

  With `base_url:` the files have to be uploaded there before anyone can compile the package.
  For a module with `port:` each target has one more file, the launcher.
  """
  use Mix.Task

  alias Bloodier.{Artifacts, Compiler, Toolchain}

  @impl true
  def run(argv) do
    {opts, args, _} =
      OptionParser.parse(argv,
        strict: [targets: :string, formats: :string, output: :string, bundle: :boolean]
      )

    module =
      case args do
        [name] ->
          Module.concat([name])

        _ ->
          Mix.raise(
            "usage: mix bloodier.package MyApp.Native [--targets a,b] [--formats tar_gz,so,static] [--bundle]"
          )
      end

    System.put_env("BLOODIER_BUILD", "1")
    Mix.Task.run("compile")
    if not Code.ensure_loaded?(module), do: Mix.raise("cannot load #{inspect(module)}")

    config = %{module.__bloodier__().config | release?: true}
    formats = parse(opts[:formats] || "tar_gz", Artifacts.formats())

    if config.port && :static in formats,
      do:
        Mix.raise(
          "a module with `port:` cannot be linked into the VM, so it has no `static` format"
        )

    if opts[:bundle] && formats == [:static],
      do:
        Mix.raise(
          "`static` archives are for linking into a VM, and `precompiled: :bundled` cannot load them. Add `tar_gz` or `so` to `--formats`"
        )

    targets = targets(opts[:targets])
    Enum.each(targets, &Toolchain.target!/1)

    dir =
      if opts[:bundle],
        do: Path.join("priv", Artifacts.bundle_dir(config)),
        else: opts[:output] || "artifacts"

    File.mkdir_p!(dir)
    functions = Bloodier.__functions__(config)

    # Each target has its own output directory. Three at a time keeps memory in check.
    built =
      targets
      |> Task.async_stream(
        fn target -> {target, build_all(config, target, formats, dir)} end,
        max_concurrency: 3,
        timeout: :infinity
      )
      |> Map.new(fn {:ok, entry} -> entry end)

    manifest =
      Artifacts.write_manifest(config, functions, merge(config, built, opts[:bundle] && dir))

    Mix.shell().info("Wrote #{manifest}")
  end

  defp build_all(config, target, formats, dir) do
    files = Map.new(formats, &{&1, build(config, target, &1, dir)})

    if config.port do
      # Built beside the library, since three targets are built at once.
      out = Path.join([config.stage, "out", target])
      launcher = Path.join(out, Compiler.launcher(out, target))
      Map.put(files, :launcher, Artifacts.pack_program(config, target, launcher, dir))
    else
      files
    end
  end

  defp build(config, target, format, dir) do
    kind = if format == :static, do: :static, else: Artifacts.kind(config)

    built = Path.join([config.stage, "out", target, "built.#{kind}"])
    Compiler.link(config, target, kind, built)
    entry = Artifacts.pack(config, target, format, built, dir)
    size = Float.round(File.stat!(Path.join(dir, entry.file)).size / 1024, 0) |> trunc()
    Mix.shell().info("#{Path.join(dir, entry.file)}  #{size} KB")
    entry
  end

  defp merge(config, built, bundle) do
    case Artifacts.read_manifest(config) do
      {:ok, %{source_hash: hash, files: files}} when hash == config.source_hash ->
        Map.merge(files, built, fn _, old, new -> Map.merge(old, new) end)

      {:ok, %{files: files}} ->
        outdated(files, built, bundle)
        built

      :none ->
        built
    end
  end

  # Files made from other source. Those in the package would be shipped for nothing.
  defp outdated(files, built, bundle) do
    gone = files |> Map.keys() |> Kernel.--(Map.keys(built)) |> Enum.sort()

    if gone != [],
      do:
        Mix.shell().info(
          "The source has changed, so the manifest no longer lists #{Enum.join(gone, ", ")}. Build them again with --targets #{Enum.join(gone, ",")}"
        )

    new = for {_, formats} <- built, {_, %{file: file}} <- formats, do: file

    if bundle do
      for {_, formats} <- files, {_, %{file: file}} <- formats, file not in new do
        File.rm(Path.join(bundle, file))
      end
    end
  end

  defp targets(nil), do: [Toolchain.host!()]

  defp targets("all"),
    do: Enum.reject(Toolchain.targets(), &(&1 == "aarch64-macos" and Toolchain.host() != &1))

  defp targets(list), do: String.split(list, ",", trim: true)

  defp parse(list, known) do
    for name <- String.split(list, ",", trim: true) do
      Enum.find(known, &(Atom.to_string(&1) == name)) ||
        Mix.raise("unknown format #{name}, expected some of #{Enum.join(known, ", ")}")
    end
  end
end
