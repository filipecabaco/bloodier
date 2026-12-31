defmodule Bloodier.ProgramTest do
  use ExUnit.Case, async: true

  alias Bloodier.{PortError, Shout}
  import Bloodier.Sample, only: [define: 2, define: 3, eventually: 1]

  defmodule Sh do
    use Bloodier.Program, otp_app: :bloodier, path: "/bin/sh"
  end

  @program "Bloodier.Program, otp_app: :bloodier"

  defp running?(command), do: match?({_, 0}, System.cmd("pgrep", ["-f", command]))

  defp sh(script, opts \\ []), do: Sh.run(["-c", script], opts)

  test "a Blood program reads its input to the end" do
    assert Shout.run([], input: "hello\nworld") == {"HELLO\nWORLD\n", 0}
    assert Shout.run() == {"", 0}
    assert Shout.run([], input: ["a", ?b, ["c\n"]]) == {"ABC\n", 0}
  end

  test "input and output stream together, whatever their size" do
    line = String.duplicate("abc", 21) <> "\n"
    input = fn -> String.duplicate(line, 1024) end |> Stream.repeatedly() |> Stream.take(500)
    up = String.upcase(line)

    size =
      [] |> Shout.stream(input: input) |> Enum.reduce(0, fn data, n -> n + byte_size(data) end)

    assert size == 500 * 1024 * 64
    assert [first | _] = [] |> Shout.stream(input: input) |> Enum.take(1)
    assert String.starts_with?(first, up)
  end

  test "input is read only as the program takes it" do
    taken = :counters.new(1, [])

    input =
      Stream.repeatedly(fn ->
        :counters.add(taken, 1, 1)
        "line\n"
      end)

    assert sh("head -n 1", input: input) == {"line\n", 0}
    assert sh("exit 0", input: input) == {"", 0}
    assert :counters.get(taken, 1) < 1_000_000
  end

  test "status, error output, arguments, folder and environment" do
    assert sh("echo a; echo b >&2; exit 3", stderr: :merge) == {"a\nb\n", 3}
    assert sh("kill -9 $$") == {"", 137}
    assert Sh.run(["-c", ~S(printf '%s|' "$@"), "x", "a b", "$HOME", "*"]) == {"a b|$HOME|*|", 0}
    assert {"/\n", 0} = sh("pwd", cd: "/")

    System.put_env("BLOODIER_TEST_SECRET", "s3cret")
    assert sh("echo $BLOODIER_TEST_SECRET$PLAIN", env: [{"PLAIN", "p"}]) == {"p\n", 0}
  end

  test "a stream raises on failure, after its output" do
    me = self()

    error =
      assert_raise PortError, fn ->
        ["-c", "echo x; exit 4"] |> Sh.stream() |> Enum.each(&send(me, &1))
      end

    assert error.reason == {:exit, 4}
    assert_received "x\n"
  end

  test "a child that is just starting is stopped too" do
    # The shell makes `sleep` at about the time the stream ends.
    # Each takes milliseconds. A CI machine once took over 5 s for one, so only a real hang fails.
    1..150
    |> Task.async_stream(
      fn _ -> ["-c", "echo x; sleep 7414"] |> Sh.stream() |> Enum.take(1) end,
      timeout: 30_000
    )
    |> Enum.each(&assert(&1 == {:ok, ["x\n"]}))

    # Long enough for one that was missed to show up.
    Process.sleep(300)
    refute running?("sleep 7414")
  end

  test "nothing outlives a timeout, an early stop or a dead caller" do
    assert %{reason: :timeout} =
             assert_raise(PortError, fn -> sh("sleep 7411 & sleep 7411", timeout: 100) end)

    ["-c", "echo x; sleep 7412"] |> Sh.stream() |> Enum.take(1)
    caller = spawn(fn -> sh("sleep 7413") end)
    assert eventually(fn -> running?("sleep 7413") end)
    Process.exit(caller, :kill)
    for n <- 7411..7413, do: assert(eventually(fn -> not running?("sleep #{n}") end))
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "a program that is missing is named" do
    {module, _} = define("Bloodier.ProgramTest.No", @program <> ~s|, path: "/nope"|)
    assert_raise PortError, ~r{/nope: No such file}, fn -> module.run() end
  end

  test "threads are provided by `main`, and the error says so" do
    compile = fn name, needs, body ->
      define("Bloodier.ProgramTest.#{name}", @program <> ", allow: [:threads]", """
      pub fn main() needs { #{needs} } fails { std.sys.IoError } { #{body} }
      fn square(x: u64) -> u64 { x * x }
      """)
    end

    squares = "std.tasks.par_map_dynamic([1u64, 2, 3], 1, square).len()"

    error =
      assert_raise Bloodier.CompileError, fn ->
        compile.("Needs", "std.tasks.Tasks", "let n = #{squares}")
      end

    assert [%{file: "lib/sample.ex", line: 5, code: :service_wiring, fix: fix}] =
             error.diagnostics

    assert fix =~ "provide { std.tasks.PoolTasks }"

    body =
      "let n = provide { std.tasks.PoolTasks } { #{squares} }; std.sys.Stdio.write_out(\"${n}\")?"

    {module, _} = compile.("Provides", "std.sys.Stdio", body)
    assert module.run() == {"3", 0}
  end

  test "Blood's compiler keeps a program to what `allow:` lists" do
    blood = """
    pub fn main() needs { std.sys.Fs, std.sys.Stdio } fails { std.sys.IoError, std.Malformed } {
        std.sys.Stdio.write_out(std.sys.Fs.read_text("mix.exs")?)?
    }
    """

    assert_raise Bloodier.CompileError, ~r/std\.sys\.Fs/, fn ->
      define("Bloodier.ProgramTest.Refused", @program, blood)
    end

    {module, _} = define("Bloodier.ProgramTest.Allowed", @program <> ", allow: [:fs]", blood)
    assert module.run() == {File.read!("mix.exs"), 0}
  end

  @tag :tmp_dir
  test "a crate may do what `caps:` and `allow:` both list", %{tmp_dir: dir} do
    write = fn caps ->
      File.mkdir_p!(Path.join(dir, "src"))

      File.write!(
        Path.join(dir, "package.blood"),
        ~s|Package { name: "tool", src: "src"#{caps} }\n|
      )

      File.write!(Path.join(dir, "src/tool.blood"), """
      namespace tool
      pub fn main() needs { std.sys.Fs, std.sys.Stdio } fails { std.sys.IoError, std.Malformed } {
          std.sys.Stdio.write_out(std.sys.Fs.read_text("mix.exs")?)?
      }
      """)
    end

    compile =
      &define("Bloodier.ProgramTest.Tool#{&1}", @program <> ", crate: #{inspect(dir)}#{&2}")

    fix = fn name, allow ->
      hd(assert_raise(Bloodier.CompileError, fn -> compile.(name, allow) end).diagnostics).fix
    end

    write.("")
    assert fix.("NoCaps", ", allow: [:fs]") =~ "add `caps: [.Stdio]`"
    write.(", caps: [.Fs, .Stdio]")
    assert fix.("NoAllow", "") =~ "add `allow: [:fs]`"
    {module, _} = compile.("Fine", ", allow: [:fs]")
    assert module.run() == {File.read!("mix.exs"), 0}
  end

  test "large input goes over in pieces, as a binary, a list or a stream that knows its end" do
    text = String.duplicate("abcdefg\n", 40_000)
    big = String.upcase(text)
    assert {^big, 0} = Bloodier.Shout.run([], input: text)
    assert {^big, 0} = Bloodier.Shout.run([], input: [text])

    assert {"A\nB\n", 0} =
             Bloodier.Shout.run([], input: Stream.take(Stream.cycle(["a\n", "b\n"]), 2))
  end

  test "mistakes in options are explained" do
    assert_raise ArgumentError, ~r/unknown options \[:inptu\]/, fn ->
      Bloodier.Shout.run([], inptu: "a")
    end

    assert_raise Bloodier.CompileError, ~r/`path:` names a finished program/, fn ->
      use = @program <> ~s|, path: "/bin/cat"|
      define("Bloodier.ProgramTest.Two", use, "pub fn main() { }")
    end
  end
end
