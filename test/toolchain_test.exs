defmodule Bloodier.ToolchainTest do
  # Not async: these change the environment of the VM.
  use ExUnit.Case

  alias Bloodier.Toolchain

  defp with_env(env, fun) do
    was = Map.new(env, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(env)

    try do
      fun.()
    after
      System.put_env(was)
    end
  end

  test "a missing compiler comes with the way to install it" do
    gone = %{"BLOODIER_BLOOD" => nil, "PATH" => "", "HOME" => "/nope", "BLOODIER_ZIG" => nil}

    with_env(gone, fn ->
      assert_raise RuntimeError, ~r{curl -fsSL https://blood-lang.org/install.sh}, fn ->
        Toolchain.blood()
      end

      assert_raise RuntimeError, ~r/BLOODIER_ZIG/, fn -> Toolchain.zig() end
    end)
  end

  test "a named compiler has to be there" do
    with_env(%{"BLOODIER_BLOOD" => "/nope"}, fn ->
      assert_raise RuntimeError,
                   ~r{BLOODIER_BLOOD is /nope, and there is no such file},
                   &Toolchain.blood/0
    end)
  end

  @tag :tmp_dir
  # Blood builds in a fraction of a second, which only helps if we do not call it for nothing.
  test "an edit runs each compiler as few times as it can", %{tmp_dir: dir} do
    log = Path.join(dir, "log")

    shim = fn name, program, word ->
      path = Path.join(dir, name)
      File.write!(path, "#!/bin/sh\necho \"#{word}\" >> #{log}\nexec #{program} \"$@\"\n")
      File.chmod!(path, 0o755)
      path
    end

    env = %{
      "BLOODIER_BLOOD" => shim.("blood", Toolchain.blood(), "$1 $2"),
      "CC" => shim.("cc", System.get_env("CC") || "cc", "cc")
    }

    ran = fn opts, head, k ->
      File.write!(log, "")
      blood = "pub fn salted(a: u64) -> u64 { a ^ #{k} }"

      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Bloodier.Sample.define(
          "Bloodier.Edited",
          "Bloodier, otp_app: :bloodier#{opts}\n  #{head}",
          blood
        )
      end)

      log |> File.read!() |> String.split("\n", trim: true) |> Enum.reject(&(&1 =~ "--version"))
    end

    salt = System.os_time()
    edit = ["check --all-errors", "--json map", "--json show", "build bloodier_glue", "cc"]

    with_env(env, fn ->
      for opts <- ["", ", port: true"] do
        ran.(opts, "", salt)
        assert ran.(opts, "", salt + 1) == edit
        # Neither an edit of the Elixir code nor going back to a known state builds anything.
        assert ran.(opts, "def hi, do: 1", salt + 1) == []
      end
    end)
  end

  @tag :tmp_dir
  test "a compiler that does not run is explained", %{tmp_dir: dir} do
    fake = Path.join(dir, "blood")

    for {script, why} <- [
          {"#!/no/such/loader", ~r/does not run here: it .*apk add gcompat/s},
          {"#!/bin/sh\necho bad libc", ~r/bad libc/}
        ] do
      File.write!(fake, script <> "\n")
      File.chmod!(fake, 0o755)

      with_env(%{"BLOODIER_BLOOD" => fake}, fn ->
        assert_raise RuntimeError, why, &Toolchain.blood_version/0
      end)
    end

    File.write!(fake, "#!/bin/sh\necho blood 9.9.9\n")

    with_env(%{"BLOODIER_BLOOD" => fake}, fn ->
      warning =
        ExUnit.CaptureIO.capture_io(:stderr, fn -> assert Toolchain.blood_version() == "9.9.9" end)

      assert warning =~ "tested with Blood"
      assert ExUnit.CaptureIO.capture_io(:stderr, &Toolchain.blood_version/0) == ""
    end)
  end

  test "cross compilers name the target in variables" do
    nerves = &%{"TARGET_ARCH" => &1, "TARGET_OS" => "linux", "TARGET_ABI" => &2}

    with_env(nerves.("aarch64", "gnu"), fn ->
      assert Toolchain.target!() == "aarch64-linux-gnu"
    end)

    with_env(nerves.("arm", "gnueabihf"), fn ->
      assert_raise RuntimeError,
                   ~r/cannot compile for arm-linux-gnueabihf.*aarch64-linux-gnu/,
                   &Toolchain.target!/0
    end)

    assert Toolchain.target() == Toolchain.host()
  end

  test "the name Erlang has for a machine tells its target" do
    for {arch, target} <- [
          {"aarch64-apple-darwin25.6.0", "aarch64-macos"},
          {"x86_64-pc-linux-gnu", "x86_64-linux-gnu"},
          {"aarch64-unknown-linux-gnu", "aarch64-linux-gnu"},
          {"x86_64-alpine-linux-musl", "x86_64-linux-musl"}
        ],
        do: assert(Toolchain.host(arch) == target)

    for arch <- ~w(x86_64-apple-darwin23.0 armv7l-unknown-linux-gnueabihf
                   riscv64-unknown-linux-gnu amd64-portbld-freebsd14.0 win32),
        do: assert(Toolchain.host(arch) == {:unsupported, arch})
  end

  @tag :tmp_dir
  test "a missing C compiler comes with the way to install it", %{tmp_dir: dir} do
    with_env(%{"CC" => "/no/such/cc"}, fn ->
      assert_raise RuntimeError, ~r{needs a C compiler, and `/no/such/cc`.*xcode-select}s, fn ->
        Bloodier.Compiler.launcher(dir, Toolchain.host())
      end
    end)
  end

  test "libraries of an application that is not there" do
    assert Bloodier.Artifacts.native("/some/folder") == "/some/folder"

    assert_raise RuntimeError, ~r/application :no_such_app/, fn ->
      Bloodier.Artifacts.native(:no_such_app)
    end
  end

  test "the processor is generic unless asked" do
    with_env(%{"BLOOD_CPU" => nil}, fn ->
      assert Toolchain.cpu(%{release?: false}) == "generic"
    end)

    with_env(%{"BLOOD_CPU" => "native"}, fn ->
      assert Toolchain.cpu(%{release?: false}) == "native"
      assert Toolchain.cpu(%{release?: true}) == "generic"
    end)
  end

  @tag :tmp_dir
  test "an answer that is no JSON is shown", %{tmp_dir: dir} do
    fake = Path.join(dir, "blood")
    File.write!(fake, "#!/bin/sh\necho it broke\n")
    File.chmod!(fake, 0o755)

    with_env(%{"BLOODIER_BLOOD" => fake}, fn ->
      assert_raise RuntimeError, ~r/blood map gave no JSON:\nit broke/, fn ->
        Toolchain.blood_json!(dir, ["map"])
      end
    end)
  end

  @tag :tmp_dir
  test "a command that Blood dropped for a newer one is tried again", %{tmp_dir: dir} do
    fake = Path.join(dir, "blood")

    File.write!(fake, """
    #!/bin/sh
    echo >> tries
    if [ $(wc -l < tries) -lt 3 ]; then
      echo '{"ok": false, "message": "source was superseded by a newer owner (pid 1, test)"}'
      exit 1
    fi
    echo '{"ok": true}'
    """)

    File.chmod!(fake, 0o755)

    with_env(%{"BLOODIER_BLOOD" => fake}, fn ->
      assert Toolchain.blood_json!(dir, ["map"]) == %{"ok" => true}
    end)
  end

  test "this machine is a target" do
    assert Toolchain.host!() in Toolchain.targets()
  end
end
