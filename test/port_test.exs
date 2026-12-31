# Every test of the NIF also has to pass when the same code runs behind a port.
defmodule Bloodier.PortParity do
  kitchen =
    "test/support/kitchen.ex"
    |> File.read!()
    |> String.replace("Bloodier.Kitchen", "Bloodier.Port.Kitchen")
    |> String.replace("otp_app: :bloodier,", "otp_app: :bloodier, port: [size: 3],")

  Code.compile_string(kitchen, "test/support/kitchen.ex")

  "test/bloodier_test.exs"
  |> File.read!()
  |> String.replace("defmodule BloodierTest", "defmodule Bloodier.PortParityTest")
  |> String.replace("Bloodier.Kitchen", "Bloodier.Port.Kitchen")
  |> String.replace(
    "use ExUnit.Case, async: true\n",
    "use ExUnit.Case, async: true\n  setup_all do\n    start_supervised!(Bloodier.Port.Kitchen)\n    :ok\n  end\n"
  )
  |> Code.compile_string("test/bloodier_test.exs")
end

defmodule Bloodier.PortTest do
  use ExUnit.Case, async: true

  alias Bloodier.Escape.{Env, Files, Jail, Net, Open}
  import Bloodier.Sample, only: [compile: 3, define: 3, eventually: 1, program: 1]
  alias Bloodier.PortError

  @eperm 1

  defp reason(fun), do: assert_raise(PortError, fun).reason

  defp linux?, do: match?({:unix, :linux}, :os.type())

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "#{pid}"], stderr_to_stdout: true))

  test "a module that is not started says so" do
    error = assert_raise PortError, fn -> Open.pid() end
    assert error.reason == :not_started
    assert Exception.message(error) =~ "add `Bloodier.Escape.Open` to the children"

    # What makes the state has arguments, so the hint names them.
    message = Exception.message(%PortError{module: Bloodier.Keeper, reason: :not_started})
    assert message =~ "add `{Bloodier.Keeper, start: [text, times]}` to the children"
  end

  test "every reason is explained" do
    for {reason, what, fix} <- [
          {:queue_timeout, "waited too long", "`queue_timeout:`"},
          {:overloaded, "too many calls wait", "`max_queue:`"},
          {:too_large, "more than 4 GB", "in parts"},
          {:nested, "no process left", "raise `size:`"},
          {{:exit, 132}, "signal 4", "BLOOD_CPU"},
          {{:exit, 139}, "signal 11", "recursion"}
        ] do
      error = %PortError{module: Jail, function: :pid, arity: 0, reason: reason}
      assert [what?, fix?] = String.split(Exception.message(error), "\n  fix: ")
      assert what? =~ what and fix? =~ fix
    end

    message = Exception.message(%PortError{module: Jail, reason: {:exit, 3}})
    assert message == "Bloodier.Escape.Jail ended with status 3"
  end

  test "its status tells how busy it is" do
    start_supervised!({Jail, size: 2})
    assert is_integer(Jail.pid())

    assert eventually(fn ->
             Bloodier.Port.status(Jail) == %{size: 2, busy: 0, starting: 0, queued: 0}
           end)
  end

  describe "the sandbox" do
    setup do
      {:ok, vm: String.to_integer(System.pid()), secret: Path.expand("mix.exs")}
    end

    @tag :tmp_dir
    test "stops C code from doing anything by default", %{vm: vm, secret: secret, tmp_dir: dir} do
      start_supervised!(Jail)
      assert Jail.open(secret, 0) == @eperm
      assert Jail.open("/etc/passwd", 0) == @eperm
      assert Jail.open(Path.join(dir, "new"), 1) == @eperm
      assert Jail.connect() == @eperm
      assert Jail.spawn() == @eperm
      assert Jail.kill(vm) == @eperm
      assert Jail.env() == 0
      assert Jail.become() != 0
    end

    test "is there before any code of the crate runs" do
      for m <- [Jail, Open], do: start_supervised!(m)
      assert Jail.early(0) != 0
      assert Jail.early(1) == @eperm
      assert Jail.early(2) == @eperm
      assert [0, refused, 0] = for(what <- 0..2, do: Open.early(what))
      assert refused not in [0, @eperm]
    end

    test "hides the variables of other processes", %{vm: vm} do
      for m <- [Jail, Net, Open], do: start_supervised!(m)
      assert Open.peek(vm) == 0
      for m <- [Jail, Net], do: assert(m.peek(vm) != 0)
    end

    @tag :tmp_dir
    test "opens only what `allow:` lists", %{secret: secret, tmp_dir: dir} do
      for m <- [Files, Net, Env], do: start_supervised!(m)
      assert Files.open(secret, 0) == 0
      assert Files.open(Path.join(dir, "new"), 1) == 0
      assert Files.connect() == @eperm
      assert Files.spawn() == @eperm

      # Allowed, and refused by the other side.
      assert Net.connect() not in [0, @eperm]
      assert Net.open("/etc/hosts", 0) == 0
      assert Net.open(secret, 0) != 0
      assert Net.open(Path.join(dir, "new2"), 1) != 0
      assert Net.spawn() == @eperm

      assert Env.env() > 0
      assert Env.open(secret, 0) == @eperm
    end

    test "gives a new process the variables of now" do
      start_supervised!(Env)
      {before, pid} = {Env.env(), Env.pid()}
      name = "BLOODIER_SET_LATER"
      System.put_env(name, "1")
      on_exit(fn -> System.delete_env(name) end)

      System.cmd("kill", ["-9", "#{pid}"])
      assert eventually(fn -> not alive?(pid) end)
      assert eventually(fn -> match?(n when n > before, Env.env()) end)
    end

    test "lets `:net` look up names" do
      for m <- [Jail, Net], do: start_supervised!(m)
      assert Net.name() == 0
      if not linux?(), do: assert(Jail.name() != 0)
    end

    @tag :tmp_dir
    test "opens only what `files:` lists", %{secret: secret, tmp_dir: dir} do
      [read, write, other] = for d <- ["read \"me\"", "write", "other"], do: Path.join(dir, d)

      for d <- [read, write, other],
          do: File.mkdir_p!(Path.join(d, "sub"))

      for d <- [read, write, other], do: File.write!(Path.join(d, "a"), "a")

      one = Path.join(other, "one")
      File.write!(one, "1")
      # A link does not lead out of what is listed.
      File.ln_s!(Path.join(other, "a"), Path.join(write, "link"))

      start_supervised!({Files, files: [read: [read, one], write: write]})
      assert Files.open(Path.join(read, "a"), 0) == 0
      assert Files.open(Path.join(write, "a"), 0) == 0
      assert Files.open(Path.join(write, "a"), 1) == 0
      assert Files.open(Path.join(write, "sub/new"), 1) == 0
      assert Files.open(one, 0) == 0

      for {path, write?} <- [
            {Path.join(read, "a"), 1},
            {Path.join(read, "new"), 1},
            {one, 1},
            {Path.join(other, "a"), 0},
            {Path.join(write, "../other/a"), 0},
            {Path.join(write, "link"), 0},
            {secret, 0},
            {"/etc/passwd", 0}
          ],
          do: assert(Files.open(path, write?) != 0, "#{path} was opened")

      for path <- [Path.join(read, "a"), Path.join(other, "a")],
          do: assert(Files.change(path) != 0)

      # What cannot be written can also not be emptied, or get another mode.
      for path <- [Path.join(read, "a"), Path.join(other, "a")] do
        assert Files.empty(path) != 0
        assert Files.remode(path) != 0
        assert File.read!(path) == "a"
      end

      if linux?(), do: assert(Files.open("/proc/#{System.pid()}/environ", 0) != 0)
    end

    test "says what is wrong with `files:`" do
      for {module, opts, why} <- [
            {Files, [files: ["/tmp"]], ~r/`files:` is `\[read:/},
            {Files, [files: [reed: "/tmp"]], ~r/`files:` is `\[read:/},
            {Files, [files: [read: "/tmp"], sandbox: false], ~r/Remove `sandbox: false`/},
            {Jail, [files: [read: "/tmp"]], ~r/needs `allow: \[:fs\]`/}
          ],
          do: assert_raise(ArgumentError, why, fn -> Bloodier.Port.start_link(module, opts) end)

      start_supervised!({Files, files: [read: "/bly/nowhere"]})
      assert {:start, "`files:` lists /bly/nowhere: No such file" <> _} = reason(&Files.pid/0)
    end

    test "keeps C code away from other programs", %{vm: vm} do
      for m <- [Jail, Net], do: start_supervised!(m)
      # A short path, since the system limits its length.
      path = Path.join(System.tmp_dir!(), "bly#{System.unique_integer([:positive])}")
      {:ok, socket} = :gen_tcp.listen(0, ifaddr: {:local, path})
      on_exit(fn -> File.rm(path) end)
      for m <- [Jail, Net], do: assert(m.unix(path) == @eperm)
      :gen_tcp.close(socket)

      # macOS accepts an owner, but can only send it a signal that is ignored.
      if linux?(),
        do: for(m <- [Jail, Net], do: assert(m.aim(vm) == @eperm))
    end
  end

  describe "a process that was taken over" do
    @thing Bloodier.PortTest.Thing

    defp says(kind, term),
      do: Bloodier.Port.read(<<kind>> <> :erlang.term_to_binary(term), [@thing])

    test "can only answer with plain data" do
      fine = {:ok, [1, 2.5, "a", nil, %{a: {1}}, %{__struct__: @thing, x: 1}]}
      assert says(0, fine) == {:ok, fine}

      for bad <- [&System.halt/1, self(), make_ref(), <<1::3>>, %{__struct__: URI, x: 1}],
          term <- [bad, [bad], [1 | bad], {:ok, bad}, %{a: bad}, %{bad => 1}],
          do: assert(says(0, term) == :broken)

      assert Bloodier.Port.read(<<0, 131, 119, 14, "bly_never_seen">>, []) == :broken
      packed = :erlang.term_to_binary(List.duplicate(0, 9_999), [:compressed])
      assert Bloodier.Port.read(<<0>> <> packed, []) == :broken

      for bytes <- ["", <<0>>, <<0, 131>>, <<7, 131, 106>>, <<0, 131, 109, 255, 255, 255, 255>>],
          do: assert(Bloodier.Port.read(bytes, []) == :broken)
    end

    test "can only raise the errors of Bloodier" do
      assert {:raised, %ArithmeticError{}} = says(1, %ArithmeticError{message: "x"})

      for bad <- [
            %{__struct__: @thing, __exception__: true},
            %RuntimeError{message: "x"},
            %ArithmeticError{message: self()},
            %Bloodier.ArgumentError{index: "1"},
            :x
          ],
          do: assert(says(1, bad) == :broken)
    end

    test "cannot make the VM hold a large answer" do
      blood = "pub fn fill(n: u64) -> Vec<u8> { Vec.filled<u8>(n, 7) }"
      module = compile("Bloodier.PortTest.Large", "port: [max_reply: 200_000]", blood)
      start_supervised!(module)
      # More than one read of the pipe.
      assert module.fill(190_000) == :binary.copy(<<7>>, 190_000)
      error = assert_raise PortError, fn -> module.fill(200_000) end
      assert error.reason == {:reply_too_large, 200_000}
      assert Exception.message(error) =~ "raise `max_reply:`"
      assert module.fill(1) == <<7>>
    end

    test "is replaced" do
      module =
        compile("Bloodier.PortTest.Forged", "port: true", """
        pub fn one() -> u8 { 1 }
        pub fn ask(f: |u8| -> ()) -> u8 { f(1); 1 }
        """)

      path = program(module)
      on_exit(fn -> File.rm(path) end)

      for {kind, term, call} <- [
            {0, &System.halt/1, &module.one/0},
            {5, [1, 2], fn -> module.ask(fn _ -> flunk("must not run") end) end}
          ] do
        extra = if kind == 5, do: <<0>>, else: ""
        reply = <<kind>> <> extra <> :erlang.term_to_binary(term)

        bytes =
          for <<(b <- <<byte_size(reply)::32, reply::binary>>)>>,
            into: "",
            do: "\\" <> String.pad_leading(Integer.to_string(b, 8), 3, "0")

        File.rm!(path)

        File.write!(path, """
        #!/bin/sh
        printf '\\000\\000\\000\\001\\002' >&4
        head -c 4 <&3 >/dev/null
        printf '#{bytes}' >&4
        exec sleep 5
        """)

        File.chmod!(path, 0o755)
        # The sandbox would not let it start a shell.
        start_supervised!({module, sandbox: false})
        for _ <- 1..2, do: assert(reason(call) == {:exit, 96})
        stop_supervised!(module)
      end
    end
  end

  test "crashes reach the caller only, and the next call works" do
    start_supervised!(Jail)
    first = Jail.pid()
    assert {:exit, status} = reason(fn -> Jail.crash() end)
    assert status > 128
    assert {:exit, _} = reason(fn -> Jail.deep(1_000_000_000) end)
    assert {:exit, 7} = reason(fn -> Jail.quit(7) end)
    assert Jail.pid() != first
  end

  test "a trap replaces the process, an error does not" do
    start_supervised!(Jail)
    pid = Jail.pid()
    assert Jail.at([5], 0) == 5
    assert_raise Bloodier.ArgumentError, fn -> Jail.at([5], -1) end
    # `true` is also a field of every exception, which once got lost on the way.
    error = assert_raise Bloodier.ArgumentError, fn -> Jail.at(true, 0) end
    assert %{__exception__: true, value: true} = error
    assert Jail.pid() == pid
    assert_raise Bloodier.TrapError, fn -> Jail.at([5], 1) end
    assert Jail.pid() != pid
    assert eventually(fn -> not alive?(pid) end)
  end

  test "a timeout stops code that ignores signals" do
    start_supervised!({Jail, timeout: 200})
    pid = Jail.pid()
    assert reason(fn -> Jail.hang() end) == :timeout
    assert eventually(fn -> not alive?(pid) end)
    assert Jail.at([1], 0) == 1
  end

  test "a timeout stops code that hides the end of its input" do
    start_supervised!({Jail, timeout: 200})
    pid = Jail.pid()
    assert reason(&Jail.deaf/0) == :timeout
    assert eventually(fn -> not alive?(pid) end)
    assert Jail.at([1], 0) == 1
  end

  test "programs it started end with it, even those that left its group" do
    start_supervised!(Open)
    pid = Open.escape()
    assert alive?(pid)
    stop_supervised!(Open)
    assert eventually(fn -> not alive?(pid) end)
  end

  test "a memory limit stops code that hoards" do
    start_supervised!({Jail, max_memory: 200_000_000})
    assert reason(fn -> Jail.hoard() end) == :memory
    assert Jail.at([1], 0) == 1
  end

  test "stopping the module ends its processes, busy or not" do
    start_supervised!({Jail, size: 2})
    pids = Enum.uniq(for _ <- 1..50, do: Jail.pid())
    caller = Task.async(fn -> reason(fn -> Jail.hang() end) end)
    Process.sleep(50)
    stop_supervised!(Jail)
    assert Task.await(caller) == :stopped
    assert eventually(fn -> not Enum.any?(pids, &alive?/1) end)
  end

  test "callers share the processes, and long calls do not hold up the others" do
    start_supervised!({Jail, size: 4, timeout: 500})
    slow = Task.async(fn -> reason(fn -> Jail.hang() end) end)
    Process.sleep(20)

    {us, _} =
      :timer.tc(fn ->
        1..200 |> Task.async_stream(fn i -> assert Jail.at([i], 0) == i end) |> Stream.run()
      end)

    assert us < 400_000
    assert Task.await(slow) == :timeout
  end

  test "large and odd arguments" do
    start_supervised!(Jail)
    big = :crypto.strong_rand_bytes(20_000_000)
    assert Jail.at(Enum.to_list(1..300), 299) == 300
    assert Jail.at(~c"abc", 1) == ?b
    assert Jail.at([18_446_744_073_709_551_615], 0) == 18_446_744_073_709_551_615

    for odd <- [self(), make_ref(), &is_atom/1, <<1::3>>, 2 ** 100, [1 | self()]] do
      error = assert_raise Bloodier.ArgumentError, fn -> Jail.at(odd, 0) end
      assert error.value == odd
    end

    assert Jail.open(big, 0) == -1
  end

  test "a new build of the module replaces its processes" do
    name = "Bloodier.PortTest.Rebuilt"
    module = compile(name, "port: true", "pub fn charge(n: i64) -> i64 { n }")
    on_exit(fn -> File.rm(program(module)) end)
    start_supervised!(module)
    assert module.charge(500) == 500

    # `apply` comes first in the new one, so `charge` has another number.
    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      compile(name, "port: true", """
      pub fn apply(n: i64) -> i64 { -n }
      pub fn charge(n: i64) -> i64 { n + 1 }
      """)
    end)

    assert module.charge(500) == 501
    assert module.apply(500) == -500
  end

  test "options are checked" do
    assert_raise ArgumentError, ~r/unknown options \[:sise\]/, fn ->
      Bloodier.Port.start_link(Jail, sise: 2)
    end

    for opts <- [[timeout: 0], [size: :infinity], [max_queue: "1"], [max_memory: -1]],
        do:
          assert_raise(ArgumentError, ~r/must be a/, fn ->
            Bloodier.Port.start_link(Jail, opts)
          end)

    assert_raise ArgumentError, ~r/has no `state:`, so it takes no `start:`/, fn ->
      Bloodier.Port.start_link(Jail, start: [1])
    end
  end

  test "the program does nothing when started by hand" do
    assert {out, 1} = System.cmd(program(Jail), [], stderr_to_stdout: true)
    assert out =~ "part of a Bloodier module"
  end

  test "a VM that has never seen the names in an error can read them" do
    # Compiling makes the atoms here, so the call runs in a VM of its own.
    blood = """
    pub enum Odd { OnlyThisTestSaysIt }
    pub fn go() -> i64 fails { Odd } { fail Odd.OnlyThisTestSaysIt }
    """

    use = "Bloodier, otp_app: :bloodier, port: true"
    {module, beam} = define("Bloodier.PortTest.Names", use, blood)
    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
    {:ok, vm, _} = :peer.start_link(%{connection: :standard_io, args: paths})
    {:ok, _} = :peer.call(vm, :application, :ensure_all_started, [:elixir])
    {:module, _} = :peer.call(vm, :code, :load_binary, [module, ~c"names", beam])
    call = "{:ok, _} = Bloodier.Port.start_link(module, []); module.go()"
    {answer, _} = :peer.call(vm, Code, :eval_string, [call, [module: module]])
    assert answer == {:error, :only_this_test_says_it}
    :peer.stop(vm)
  end
end
