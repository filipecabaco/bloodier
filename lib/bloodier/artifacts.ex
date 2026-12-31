defmodule Bloodier.Artifacts do
  @moduledoc false
  # Prebuilt libraries. A manifest per module records the hash of the source it
  # was built from, the function signatures, and a checksum for every file.

  alias Bloodier.{Config, Toolchain}

  @formats %{so: ".so", tar_gz: ".tar.gz", static: ".a"}

  def formats, do: Map.keys(@formats)

  @doc "Whether the module is a library for the VM or a program behind a port."
  def kind(config), do: if(config.port, do: :port, else: :nif)
  @doc "The folder that libraries are built into. It exists after this."
  def dir!(config) do
    dir = built(config)
    File.mkdir_p!(dir)
    dir
  end

  defp built(config), do: config.dir || Path.join([Mix.Project.app_path(), "priv", "native"])

  @doc "The folder that libraries run from, given an application or a folder."
  def native(dir) when is_binary(dir), do: dir

  def native(app) do
    case :code.priv_dir(app) do
      {:error, _} ->
        raise "the application #{inspect(app)}, with the compiled Blood code, is not available"

      dir ->
        Path.join(dir, "native")
    end
  end

  @doc "Whether something that was built is gone."
  def lost?(config, file), do: not File.exists?(Path.join(built(config), file))

  def extension(config), do: if(config.port, do: ".port", else: ".so")
  def manifest_path(config), do: Path.join(["bloodier", "#{config.name}.manifest"])
  def bundle_dir(config), do: Path.join(["bloodier", config.name])

  def file_name(config, target, format),
    do:
      "#{config.name}-#{String.slice(config.source_hash, 0, 12)}-#{target}#{if format == :so, do: extension(config), else: Map.fetch!(@formats, format)}"

  @doc "Installs a prebuilt library into `priv`, or answers `:build`."
  def fetch(%{precompiled: nil}, _), do: :build

  def fetch(config, priv) do
    host = Toolchain.target()

    with false <- System.get_env("BLOODIER_BUILD") in ["1", "true"],
         {:ok, manifest} <- read_manifest(config),
         true <- manifest.source_hash == config.source_hash or :stale,
         %{} = files <- manifest.files[host] || :no_target do
      {format, entry} = pick(config, files)
      library = "#{config.name}-#{String.slice(entry.sha256, 0, 12)}"
      out = Path.join(priv, library <> extension(config))
      if File.exists?(out), do: used(config, out), else: install(config, format, entry, priv, out)

      tools = %{
        launcher: config.port && install_program(config, files.launcher, priv)
      }

      {:ok, manifest.functions, library, tools}
    else
      :stale ->
        warn(
          config,
          "the Blood source changed since the precompiled libraries were made; building from source"
        )

        :build

      :no_target ->
        warn(config, "no precompiled library for #{inspect(host)}; building from source")
        :build

      :none ->
        warn(
          config,
          "there is no manifest at priv/#{manifest_path(config)}, so nothing precompiled can be used; building from source. " <>
            "Make one with `mix bloodier.package #{inspect(config.module)}`"
        )

        :build

      _ ->
        :build
    end
  end

  defp warn(config, message), do: IO.warn("#{inspect(config.module)}: #{message}", [])

  defp pick(config, files) do
    wanted = if is_list(config.precompiled), do: config.precompiled[:format]
    loadable = Map.drop(files, [:static, :launcher, :node])

    cond do
      wanted && loadable[wanted] ->
        {wanted, loadable[wanted]}

      wanted ->
        raise "#{inspect(config.module)}: no precompiled #{inspect(wanted)} file, only #{inspect(Map.keys(loadable))}"

      true ->
        loadable |> Enum.sort() |> List.first() || raise("the manifest lists no loadable library")
    end
  end

  # The program that starts the ones behind ports, or the one that is a node. Its name has the
  # hash of its source.
  defp install_program(config, entry, priv) do
    out = Path.join(priv, entry.name)

    if not File.exists?(out) do
      data = checked(config, entry)

      put(out, fn tmp ->
        File.write!(tmp, data)
        File.chmod!(tmp, 0o755)
      end)
    end

    entry.name
  end

  defp checked(config, entry) do
    data = load(config, entry.file)
    actual = Config.hash(data)

    if actual != entry.sha256 do
      raise "#{entry.file} does not match its checksum: expected #{entry.sha256}, got #{actual}"
    end

    data
  end

  defp install(config, format, entry, priv, out) do
    data = checked(config, entry)

    library =
      case format do
        :so ->
          data

        :tar_gz ->
          {:ok, [{_, library}]} = :erl_tar.extract({:binary, data}, [:memory, :compressed])
          library
      end

    replace(config, priv, out, &File.write!(&1, library))
  end

  @doc """
  Writes a library beside its final path, moves it in place and drops the ones that nothing
  uses any more. Without `write` the library is there already.
  """
  def replace(config, priv, out, write) do
    if write do
      put(out, fn tmp ->
        write.(tmp)
        if config.port, do: File.chmod!(tmp, 0o755)
      end)
    end

    kept = used(config, out)

    for old <- Path.wildcard(Path.join(priv, "#{config.name}-*")),
        Path.rootname(Path.basename(old)) not in Enum.map(kept, &Path.rootname/1) and
          Path.basename(old) =~ ~r/^#{Regex.escape(config.name)}-[0-9a-f]{12}\.(so|port|node)$/,
        do: File.rm(old)

    out
  end

  # `priv` is often one folder for dev, test and prod, so each notes which library it uses,
  # and the others leave that one alone.
  defp used(config, out) do
    note = Path.join([Config.stages(), "libraries", config.name])
    File.mkdir_p!(Path.dirname(note))
    File.write!(note, Path.basename(out))

    # The same place in every environment: _build/dev, _build/test and so on.
    Mix.Project.build_path()
    |> Path.dirname()
    |> Path.join("*/bloodier/libraries/#{config.name}")
    |> Path.wildcard()
    |> Enum.map(&File.read!/1)
    |> Enum.concat([Path.basename(out)])
  end

  defp load(%{precompiled: :bundled} = config, file),
    do: File.read!(Path.join(["priv", bundle_dir(config), file]))

  defp load(config, file) do
    url = String.trim_trailing(Keyword.fetch!(config.precompiled, :base_url), "/") <> "/" <> file

    case URI.parse(url) do
      %{scheme: "file", path: path} -> File.read!(path)
      %{scheme: "https"} -> download(url)
      _ -> raise "`base_url` must be https:// or file://, got #{url}"
    end
  end

  defp download(url) do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(:get, {String.to_charlist(url), []}, [ssl: ssl, timeout: 120_000],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _, body}} -> body
      {:ok, {{_, status, _}, _, _}} -> raise "downloading #{url} answered #{status}"
      {:error, reason} -> raise "downloading #{url} failed: #{inspect(reason)}"
    end
  end

  # -- manifest -------------------------------------------------------------

  def read_manifest(config) do
    case :file.consult(Path.join("priv", manifest_path(config))) do
      {:ok, [%{version: 1} = manifest]} -> {:ok, manifest}
      _ -> :none
    end
  end

  def write_manifest(config, functions, files) do
    path = Path.join("priv", manifest_path(config))
    File.mkdir_p!(Path.dirname(path))

    manifest = %{
      version: 1,
      source_hash: config.source_hash,
      blood: Toolchain.blood_version(),
      functions: functions,
      files: files
    }

    File.write!(
      path,
      :io_lib.format(~c"%% Written by mix bloodier.package. Do not edit.~n~tp.~n", [manifest])
      |> :unicode.characters_to_binary()
    )

    path
  end

  @doc "Packs a built file in `format`, returning its manifest entry."
  def pack(config, target, format, built, dir) do
    file = file_name(config, target, format)
    path = Path.join(dir, file)

    case format do
      :tar_gz ->
        :ok =
          :erl_tar.create(path, [{~c"#{config.name}#{extension(config)}", File.read!(built)}], [
            :compressed
          ])

      _ ->
        File.cp!(built, path)
    end

    %{file: file, sha256: Config.hash(File.read!(path))}
  end

  @doc "Adds the launcher that a port needs, returning its manifest entry."
  def pack_program(config, target, built, dir) do
    name = Path.basename(built)
    file = "#{config.name}-#{name}-#{target}"
    File.cp!(built, Path.join(dir, file))
    %{name: name, file: file, sha256: Config.hash(File.read!(built))}
  end

  @doc """
  Makes a file with `write`, which gets a temporary path, and moves it to `out` when done.

  Several VMs may build at once, so the name is random. If two wrote to one file, macOS
  could refuse to run it from then on.
  """
  def put(out, write) do
    tmp = "#{out}.#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.tmp"

    try do
      write.(tmp)
      File.rename!(tmp, out)
    after
      # Only there if something went wrong.
      File.rm(tmp)
    end
  end
end
