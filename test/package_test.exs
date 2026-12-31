defmodule Bloodier.PackageTest do
  # Not async: manifests live in the project's own `priv`, and the task sets a variable.
  use ExUnit.Case

  import ExUnit.CaptureIO
  alias Bloodier.{Artifacts, Config, Stats, Toolchain}
  alias Mix.Tasks.Bloodier.Package

  @zig System.get_env("BLOODIER_ZIG") || System.find_executable("zig")
  @moduletag :tmp_dir

  setup do
    config = Stats.__bloodier__().config
    was = System.get_env("BLOODIER_BUILD")

    on_exit(fn ->
      if was, do: System.put_env("BLOODIER_BUILD", was), else: System.delete_env("BLOODIER_BUILD")
      File.rm(Path.join("priv", Artifacts.manifest_path(config)))
      File.rm_rf!(Path.join("priv", Artifacts.bundle_dir(config)))
    end)

    %{config: config}
  end

  defp package(args), do: capture_io(fn -> Package.run(["Bloodier.Stats" | args]) end)

  test "writes every format for this machine, and adds to the manifest", context do
    %{config: config, tmp_dir: dir} = context
    host = Toolchain.host!()

    assert package(["--output", dir]) =~ "Wrote priv/bloodier/#{config.name}.manifest"
    assert {:ok, %{files: %{^host => files}}} = Artifacts.read_manifest(config)
    assert Map.keys(files) == [:tar_gz]

    package(["--output", dir, "--formats", "so,static"])
    assert {:ok, manifest} = Artifacts.read_manifest(config)
    assert manifest.source_hash == config.source_hash
    files = manifest.files[host]
    assert files |> Map.keys() |> Enum.sort() == [:so, :static, :tar_gz]

    for {_, %{file: file, sha256: sum}} <- files,
        do: assert(Config.hash(File.read!(Path.join(dir, file))) == sum)

    assert "!<arch>" <> _ = File.read!(Path.join(dir, files.static.file))
    packed = File.read!(Path.join(dir, files.tar_gz.file))
    assert {:ok, [{_, library}]} = :erl_tar.extract({:binary, packed}, [:memory, :compressed])
    assert library == File.read!(Path.join(dir, files.so.file))
  end

  test "`--bundle` writes where `precompiled: :bundled` looks", %{config: config} do
    package(["--bundle", "--formats", "so"])
    {:ok, manifest} = Artifacts.read_manifest(config)
    %{so: %{file: file}} = manifest.files[Toolchain.host!()]
    assert File.regular?(Path.join(["priv", Artifacts.bundle_dir(config), file]))
  end

  if @zig do
    test "builds for other systems", %{config: config, tmp_dir: dir} do
      targets = ~w(x86_64-linux-gnu aarch64-linux-musl) -- [Toolchain.host()]
      package(["--output", dir, "--formats", "so", "--targets", Enum.join(targets, ",")])
      {:ok, manifest} = Artifacts.read_manifest(config)

      # Bytes 18 and 19 of an ELF file name the processor.
      for target <- targets do
        machine = if target =~ "x86_64", do: 62, else: 183
        file = Path.join(dir, manifest.files[target].so.file)

        assert <<0x7F, "ELF", _::binary-size(14), ^machine::16-little, _::binary>> =
                 File.read!(file)
      end
    end
  end

  test "mistakes are explained before anything is built" do
    raises = fn args, error, why -> assert_raise error, why, fn -> Package.run(args) end end

    raises.([], Mix.Error, ~r/usage: mix bloodier.package/)
    raises.(["No.Such.Module"], Mix.Error, ~r/cannot load No.Such.Module/)

    raises.(
      ["Bloodier.Stats", "--formats", "zip"],
      Mix.Error,
      ~r/unknown format zip, expected some of/
    )

    raises.(
      ["Bloodier.Stats", "--targets", "vax"],
      ArgumentError,
      ~r/unknown target "vax", expected one of: aarch64-/
    )

    raises.(
      ["Bloodier.Stats", "--formats", "static", "--bundle"],
      Mix.Error,
      ~r/cannot load them/
    )

    raises.(["Bloodier.Keeper", "--formats", "static"], Mix.Error, ~r/has no `static` format/)
  end

  test "after a change the manifest says what has to be built again", context do
    %{config: config, tmp_dir: dir} = context
    old = %{so: %{file: "old-vax.so", sha256: "0"}}
    stale = %{config | source_hash: "before"}

    for {args, file} <- [
          {["--bundle"], Path.join(["priv", Artifacts.bundle_dir(config), "old-vax.so"])},
          {["--output", dir], Path.join(dir, "old-vax.so")}
        ] do
      Artifacts.write_manifest(stale, [], %{"vax" => old, Toolchain.host!() => old})
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "")
      assert package(args) =~ "no longer lists vax. Build them again with --targets vax"
      # Only what would be shipped in the package is removed.
      assert File.exists?(file) == "--bundle" not in args
    end
  end

  test "a port comes with its launcher" do
    config = Bloodier.Port.Calls.__bloodier__().config
    bundle = Path.join("priv", Artifacts.bundle_dir(config))

    on_exit(fn ->
      File.rm(Path.join("priv", Artifacts.manifest_path(config)))
      File.rm_rf!(bundle)
    end)

    capture_io(fn -> Package.run(["Bloodier.Port.Calls", "--bundle"]) end)
    {:ok, manifest} = Artifacts.read_manifest(config)
    %{launcher: launcher} = manifest.files[Toolchain.host!()]

    # Installed in a fresh place, it runs.
    System.delete_env("BLOODIER_BUILD")
    into = Path.join(bundle, "installed")
    File.mkdir_p!(into)
    assert {:ok, _, library, tools} = Artifacts.fetch(%{config | precompiled: :bundled}, into)
    assert tools == %{launcher: launcher.name}
    assert File.exists?(Path.join(into, library <> ".port"))
    assert {out, 1} = System.cmd(Path.expand(tools.launcher, into), [], stderr_to_stdout: true)
    assert out =~ "part of Bloodier"
  end
end
