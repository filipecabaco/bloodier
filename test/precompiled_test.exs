defmodule Bloodier.PrecompiledTest do
  # Not async: manifests live in the project's own `priv`.
  use ExUnit.Case

  import ExUnit.CaptureIO
  alias Bloodier.{Artifacts, Compiler, Sample, Toolchain}

  @moduletag :tmp_dir
  @blood "pub fn v() -> u8 { 1 }"

  defp compile(precompiled, blood \\ @blood) do
    opts = "precompiled: #{inspect(precompiled)}"
    Sample.compile("Bloodier.PrecompiledTest.Sample", opts, blood)
  end

  # Builds once. Each test then starts with a copy of the files and the manifest.
  setup_all do
    made = Path.join(Mix.Project.build_path(), "precompiled_test")
    File.rm_rf!(made)
    File.mkdir_p!(made)

    # With no manifest yet this builds from source.
    module = compile(base_url: "file://#{made}")
    config = module.__bloodier__().config
    unload(module)

    built = Compiler.link(config, Toolchain.host(), :nif, Path.join(made, "built.so"))
    formats = [:so, :tar_gz]
    entries = Map.new(formats, &{&1, Artifacts.pack(config, Toolchain.host(), &1, built, made)})
    on_exit(fn -> File.rm_rf!(made) end)
    %{config: config, entries: entries, functions: Bloodier.__functions__(config), made: made}
  end

  setup %{config: config, entries: entries, made: made, tmp_dir: dir} = context do
    bundle = Path.join("priv", Artifacts.bundle_dir(config))
    File.mkdir_p!(bundle)

    for {_, %{file: file}} <- entries,
        to <- [dir, bundle],
        do: File.cp!(Path.join(made, file), Path.join(to, file))

    files = %{Toolchain.host() => entries}
    manifest = Artifacts.write_manifest(config, context.functions, files)

    on_exit(fn ->
      File.rm_rf!(bundle)
      File.rm!(manifest)
      unload(config.module)
    end)
  end

  defp unload(module) do
    :code.purge(module)
    :code.delete(module)
    :code.purge(module)

    for f <- Path.wildcard("_build/**/priv/native/bloodier__precompiled_test__sample-*.so"),
        do: File.rm(f)
  end

  # A stage directory appears only when Blood code is built.
  defp built_from_source?(config, fun) do
    File.rm_rf!(config.stage)
    fun.()
    File.exists?(config.stage)
  end

  test "each format loads without building", %{config: config, tmp_dir: dir} do
    for source <- [
          :bundled,
          [base_url: "file://#{dir}", format: :so],
          [base_url: "file://#{dir}", format: :tar_gz]
        ] do
      refute built_from_source?(config, fn -> assert compile(source).v() == 1 end)
      unload(config.module)
    end
  end

  test "a file that does not match its checksum is refused", %{tmp_dir: dir, entries: entries} do
    File.write!(Path.join(dir, entries.so.file), "tampered", [:append])

    assert_raise RuntimeError, ~r/does not match its checksum/, fn ->
      compile(base_url: "file://#{dir}", format: :so)
    end
  end

  test "changed source never loads the old binary", %{config: config, tmp_dir: dir} do
    warning =
      capture_io(:stderr, fn ->
        assert built_from_source?(config, fn ->
                 assert compile([base_url: "file://#{dir}"], "pub fn v() -> u8 { 2 }").v() == 2
               end)
      end)

    assert warning =~ "source changed since the precompiled libraries were made"
  end

  test "plain http is refused" do
    assert_raise RuntimeError, ~r/must be https/, fn ->
      compile(base_url: "http://example.com")
    end
  end

  test "a format that was not packaged is named", %{config: config, tmp_dir: dir} do
    {:ok, manifest} = Artifacts.read_manifest(config)
    files = Map.update!(manifest.files, Toolchain.host(), &Map.delete(&1, :so))
    Artifacts.write_manifest(config, manifest.functions, files)

    assert_raise RuntimeError, ~r/no precompiled :so file, only \[:tar_gz\]/, fn ->
      compile(base_url: "file://#{dir}", format: :so)
    end
  end

  test "without a library for this machine it builds", %{config: config, tmp_dir: dir} do
    {:ok, manifest} = Artifacts.read_manifest(config)
    Artifacts.write_manifest(config, manifest.functions, %{"vax" => %{}})

    warning =
      capture_io(:stderr, fn ->
        assert built_from_source?(config, fn ->
                 assert compile(base_url: "file://#{dir}").v() == 1
               end)
      end)

    assert warning =~ "no precompiled library for #{inspect(Toolchain.host())}"
  end

  test "a download that fails names the address" do
    # A server that hangs up, so no test depends on the network.
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      with {:ok, socket} <- :gen_tcp.accept(listen), do: :gen_tcp.close(socket)
    end)

    assert_raise RuntimeError, ~r{downloading https://127.0.0.1:#{port}/.* failed}, fn ->
      compile(base_url: "https://127.0.0.1:#{port}")
    end
  end
end
