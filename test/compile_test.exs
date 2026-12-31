defmodule Bloodier.CompileTest do
  use ExUnit.Case, async: true

  alias Bloodier.Sample

  defp compile(name, opts \\ "", blood),
    do: Sample.compile("Bloodier.CompileTest.#{name}", opts, blood)

  defp refused(name, opts \\ "", blood),
    do: Sample.refused("Bloodier.CompileTest.#{name}", opts, blood)

  test "type errors point at the .ex line" do
    error = refused("TypeError", "  pub fn f(a: i64) -> str {\n    a\n  }")

    assert %{file: "lib/sample.ex", line: 6, column: 7, diagnostics: [d]} = error
    assert %{code: :type_mismatch, source: "      a", fix: "write " <> _} = d
    assert Exception.message(error) =~ "lib/sample.ex:6:7: expected `str`, found `i64`"
  end

  test "every problem is reported at once, in order, with a fix and no internal names" do
    blood = """
    pub fn size(s: str) -> u64 { s.lenght() }
    pub fn big(a: u64, b: u64) -> u64 { a.max(b) }
    pub fn own(x: [i64]) -> Vec<i64> { x }
    pub fn quit(x: i64) -> i64 { fail Bad {} }
    struct Bad {}\
    """

    error = refused("Many", blood)

    assert [
             %{code: :dot_call, line: 5, fix: "did you mean `.len`?"},
             %{code: :dot_call, line: 6, fix: "call the function: `std.num.max" <> _},
             %{code: :type_mismatch, line: 7, fix: "copy the slice with `.to_vec()`"},
             %{code: :unhandled_failure, line: 8, fix: "add `fails { Bad }`" <> _}
           ] = error.diagnostics

    message = Exception.message(error)
    assert message =~ "4 problems"
    refute message =~ "native"
    refute message =~ "user/src"
    # The caret is under the start of the expression it is about.
    [_, source, caret | _] = message |> String.split("\n\n") |> Enum.at(1) |> String.split("\n")
    assert String.at(source, byte_size(caret) - 1) == "s"
  end

  test "the code in usage-rules.md compiles and does what it says" do
    blood =
      ~r/```blood\n(.*?)```/s
      |> Regex.scan(File.read!("usage-rules.md"))
      |> Enum.map_join("\n", &List.last/1)

    module = compile("Rules", "refs: [:Counter]", blood)
    assert module.sum([1.0, 2.0]) == 3.0
    assert module.upcase("abc-Z") == "ABC-Z"
    assert module.frequencies(["a", "b", "a"]) == %{"a" => 2, "b" => 1}
    assert module.mean([]) == {:error, :empty}
    assert module.at([7], 1) == nil
    counter = module.counter()
    assert [module.bump(counter, 2), module.bump(counter, 3)] == [2, 5]
    assert module.total([counter | module.counters(3)]) == 5
    assert module.first_line("a\nbc\nd", &(byte_size(&1) > 1)) == "bc"
    assert module.price("x") == {:error, {:bad, "x"}}
    assert module.prices(["1.5", "x", "20"]) == [20.0, 1.5]
    assert module.labels(%{"pen" => 3}) == ["pen: 3"]
    assert module.distance(3.0, 4.0) == 5.0
  end

  # Whole modules in the documentation, for the reader to paste.
  test "the modules in the documentation compile" do
    names =
      for file <- [
            "README.md",
            "usage-rules.md",
            "lib/bloodier.ex",
            "lib/bloodier/port.ex",
            "lib/bloodier/program.ex"
          ],
          text = file |> File.read!() |> String.replace("\\\"", "\""),
          [module, _, _] <-
            Regex.scan(
              ~r/^( *)defmodule MyApp\.(?:(?!^\1end$).)*~B("""|\'\'\').*?^\1end$/ms,
              text
            ) do
        source =
          module
          |> String.replace(":my_app", ":bloodier")
          |> String.replace("MyApp.", "Bloodier.CompileTest.Docs#{:erlang.phash2(file)}.")

        [{name, _} | _] = source |> Code.compile_string(file) |> Enum.sort()
        {file, name}
      end

    assert length(names) == 6, inspect(names)
    {_, words} = Enum.find(names, fn {_, name} -> inspect(name) =~ ~r/Words$/ end)
    assert %{word: "a", count: 2} = words.top("a b a")
  end

  test "problems with a signature point at the function" do
    error = refused("Place", "fn a() -> u8 { 1 }\npub fn f(mut x: u8) -> bool { true }")

    assert %{line: 6, diagnostics: [%{code: :unsupported_mut, fix: "write it as" <> _}]} = error
  end

  test "a `Vec` of numbers that is only read gets advice" do
    warning =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        # Advice comes with a build, so the code has to be new to the cache.
        id = System.unique_integer([:positive])

        compile(
          "Advice",
          "// #{System.os_time()} #{id}\npub fn n(xs: Vec<f64>) -> u64 { xs.len() }"
        )
      end)

    assert warning =~ "Take `xs: [f64]`"
    assert warning =~ "lib/sample.ex:6"
  end

  test "a NIF that can call itself without a limit gets advice" do
    build = fn name, opts, blood ->
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        compile(name, opts, "// #{System.os_time()}\n" <> blood)
      end)
    end

    blood = """
    pub fn down(n: u64) -> u64 { if n == 0 { 0 } else { down(n - 1) } }
    fn even(n: u64) -> bool { if n == 0 { true } else { odd(n - 1) } }
    fn odd(n: u64) -> bool { if n == 0 { false } else { even(n - 1) } }
    pub fn parity(n: u64) -> bool { even(n) }
    // Neither text nor a comment calls anything: fine()
    pub fn fine(n: u64) -> str { "fine($n)" }
    test "a test calls what it tests" { assert fine(1) == "fine(1)" }
    """

    warning = build.("Deep", "", blood)
    assert warning =~ "down can call itself"
    assert warning =~ "nifs: [down: [max_steps: 10_000]]"
    assert warning =~ "parity uses even, which can call itself"
    refute warning =~ ~r/\bfine\b/
    assert warning =~ "lib/sample.ex:6"

    refute build.("DeepLimited", "max_steps: 10_000", blood) =~ "itself"
    refute build.("DeepPort", "port: true", blood) =~ "itself"
  end

  test "a step budget ends recursion before the stack does" do
    module =
      compile(
        "Endless",
        "max_steps: 10_000",
        "pub fn go(n: u64) -> u64 { go(n + 1).wrapping_add(n) }"
      )

    assert %Bloodier.TrapError{reason: :step_budget_exceeded} =
             catch_error(module.go(0))
  end

  @tag :network
  test "official packages can be used, and their types can appear in signatures" do
    blood =
      "pub fn count(p: str, t: [u8]) -> u64 fails { regex.Refused } {\n  regex.find_all_bytes(regex.Matcher.compile(p, regex.CompileOptions {})?, t).len()\n}"

    module = compile("Deps", "deps: [\"regex\"]", blood)
    assert module.count("[0-9]+", "a1 b22 c") == {:ok, 2}
    assert {:error, _} = module.count("(", "")
  end

  test "errors that Bloodier has no advice for still come with their place" do
    for {name, blood} <- [
          {"Syntax", "pub fn f(n: u64) -> u64 { let = n }"},
          {"Mismatch", "pub fn f(n: u64) -> u64 { \"text\" }"}
        ] do
      error = Sample.refused("Bloodier.CompileTest.Plain#{name}", blood)

      assert %{file: "lib/sample.ex", line: 5, diagnostics: [%{message: <<_, _::binary>>} | _]} =
               error
    end
  end

  test "a function cannot be a result" do
    error =
      Sample.refused(
        "Bloodier.CompileTest.Gives",
        "pub fn f(n: u64) -> fn(u64) -> u64 { let g: fn(u64) -> u64 = { x => x + 1 }; g }"
      )

    assert Exception.message(error) =~ "unsupported type near `:fn`"
  end

  test "a struct without fields is an empty map" do
    module =
      compile("Empty", """
      pub struct Nothing {}
      pub fn same(n: Nothing) -> Nothing { Nothing {} }
      """)

    assert module.same(%{}) == %{}
    assert_raise Bloodier.ArgumentError, fn -> module.same(1) end
  end

  test "a trap without details still has a message" do
    e = %Bloodier.TrapError{module: Sample, function: :f, arity: 0, reason: :trap, detail: ""}
    assert Exception.message(e) =~ "Sample.f/0 trapped"
  end

  test "private functions stay private" do
    module =
      compile("Private", "fn hidden() -> u8 { 1 }\npub fn shown() -> u8 { hidden() }")

    assert module.shown() == 1
    refute function_exported?(module, :hidden, 0)
  end

  test "recompiling changed code runs the new code" do
    module = compile("Reload", "pub fn v() -> u8 { 1 }")
    assert module.v() == 1
    :code.purge(module)
    module = compile("Reload", "pub fn v() -> u8 { 2 }")
    assert module.v() == 2
  end

  test "errors past line 9 keep their place" do
    blood = String.duplicate("// filler\n", 120) <> "pub fn f(a: i64) -> str { a }"
    error = refused("Far", blood)
    assert %{line: 125, column: column, diagnostics: [%{code: :type_mismatch}]} = error
    assert column > 1
  end

  test "`allow: [:threads]` runs loops in parallel, off the normal schedulers" do
    blood = """
    pub fn squares(xs: [u64]) -> Vec<u64> needs { std.tasks.Tasks } {
        std.tasks.par_map_dynamic(xs, 64, |x| { x * x })
    }
    pub fn boom(xs: [u64]) -> Vec<u64> needs { std.tasks.Tasks } {
        std.tasks.par_map_dynamic(xs, 1, |x| { 10 / (x - x) })
    }
    """

    assert Exception.message(refused("Seq", blood)) =~ ~r/allow: \[:threads\]/
    module = compile("Par", "allow: [:threads]", blood)
    xs = Enum.to_list(1..10_000)

    1..20
    |> Task.async_stream(fn _ -> assert module.squares(xs) == Enum.map(xs, &(&1 * &1)) end)
    |> Stream.run()

    assert %{reason: :division_by_zero} =
             assert_raise(Bloodier.TrapError, fn -> module.boom(xs) end)

    assert module.squares([3]) == [9]
    assert Enum.all?(module.__bloodier__().functions, &(&1.schedule == :dirty_cpu))
  end

  test "with `above:` only calls with a large argument go to a dirty scheduler" do
    above = "[schedule: {:dirty_cpu, above: 1_000}]"

    module =
      compile(
        "Above",
        "nifs: [bytes: #{above}, items: #{above}, keys: #{above}, up: #{above}]",
        """
        pub fn bytes(n: u64, b: [u8]) -> u64 { n + b.len() }
        pub fn items(xs: Vec<str>) -> u64 { xs.len() }
        pub fn keys(m: Map<u64, u64>) -> u64 { m.len() }
        pub fn up(k: u8, mut b: [u8]) { for i in 0..b.len() { b[i] = b[i] + k } }
        """
      )

    text = &String.duplicate("a", &1)

    for {name, small, large} <- [
          {:bytes, [1, text.(999)], [1, text.(1_001)]},
          {:items, [List.duplicate("a", 1_000)], [List.duplicate("a", 1_001)]},
          {:keys, [Map.new(1..1_000, &{&1, 1})], [Map.new(1..1_001, &{&1, 1})]},
          {:up, [1, text.(1_000)], [1, text.(1_001)]}
        ] do
      assert {_, false} = scheduled(module, name, small)
      assert {_, true} = scheduled(module, name, large)
    end

    assert {1_002, true} = scheduled(module, :bytes, [1, text.(1_001)])
    assert module.up(1, text.(2_000)) == String.duplicate("b", 2_000)
    # Errors are the same after the way to another scheduler.
    assert %{reason: :integer_overflow} =
             assert_raise(Bloodier.TrapError, fn -> module.up(200, text.(2_000)) end)

    error = assert_raise Bloodier.ArgumentError, fn -> module.items(List.duplicate(1, 2_000)) end
    assert error.index == 1
    assert_raise Bloodier.ArgumentError, fn -> module.items([1 | 2]) end
  end

  # What a call returns, and whether it ran on a dirty scheduler.
  defp scheduled(module, name, args) do
    task =
      Task.async(fn ->
        receive do: (:go -> apply(module, name, args))
      end)

    :erlang.trace(task.pid, true, [:running_procs, :scheduler_id])
    send(task.pid, :go)
    result = Task.await(task)
    ref = :erlang.trace_delivered(task.pid)
    assert_receive {:trace_delivered, _, ^ref}
    {result, dirty?(task.pid, module, name)}
  end

  # A trace gives every dirty scheduler the number 0. The VM may also collect garbage on one.
  defp dirty?(pid, module, name) do
    receive do
      {:trace, ^pid, :in, {^module, ^name, _}, 0} -> true
      {:trace, ^pid, _, _, _} -> dirty?(pid, module, name)
    after
      0 -> false
    end
  end

  test "function types, closures and slices as Blood writes them now" do
    module =
      compile("Arrows", """
      pub enum E { Bad }
      pub fn two(f: (str, u64) -> bool) -> bool { f("a", 1) }
      pub fn none(f: () -> str) -> u64 { f().len() }
      pub fn unit(f: i64 -> ()) { f(3) }
      pub fn tuple(f: ((u8, u8)) -> u64) -> u64 { f((1, 2)) }
      pub fn floats(f: u64 -> Vec<f64>, g: f64 -> f64) -> f64 {
          let t: f64 = 0.0
          for x in f(3) { t += g(x) }
          t
      }
      pub fn count(ws: Vec<str>) -> Map<str, u64> {
          let out: Map<str, u64> = Map.new()
          for w in ws { out.update_or_insert_str(w, { => 1 }, { mut n => n += 1 }) }
          out
      }
      pub fn check(n: i64) fails { E } { if n < 0 { fail E.Bad } }
      pub fn views(xs: [view str]) -> u64 { let t: u64 = 0; for x in xs { t += x.len() }; t }
      pub fn edit(mut xs: [i64]) { for i in 0..xs.len() { xs[i] += 1 } }
      pub fn own(move s: str) -> str { s }
      """)

    assert module.two(&(&1 == "a" and &2 == 1))
    assert module.none(fn -> "abc" end) == 3
    assert module.unit(&send(self(), &1)) == :ok
    assert_received 3
    assert module.tuple(fn {a, b} -> a + b end) == 3
    assert module.floats(&List.duplicate(1.5, &1), &(&1 * 2)) == 9.0
    assert module.count(~w(a b a)) == %{"a" => 2, "b" => 1}
    assert {module.check(1), module.check(-1)} == {:ok, {:error, :bad}}
    assert module.views(["a", "bc"]) == 3
    assert module.edit([1, 2]) == [2, 3]
    assert module.own("x") == "x"
  end

  test "Blood tests report their failure" do
    module =
      compile("Failing", """
      pub fn v() -> u8 { 2 }
      test "v is" { assert v() == 2 }
      test "v is three" { assert v() == 3 }
      test "say \\"v\\"" (seed: u64) { assert seed < 5 }
      test "past the end" { let xs: Vec<u64> = []; assert xs[v().to_u64()] == 1 }
      """)

    assert ["v is", "v is three", ~s(say "v"), "past the end"] = Bloodier.Test.names(module)

    results = Bloodier.Test.run(module)
    # Not failed by the test whose name starts with its own.
    assert :ok = Bloodier.Test.result(results, "v is")
    assert {:error, output} = Bloodier.Test.result(results, "v is three")
    assert output =~ "2 != 3"
    assert output =~ "lib/sample.ex:7"
    refute output =~ "native:"
    assert {:error, output} = Bloodier.Test.result(results, ~s(say "v"))
    assert output =~ "with seed 5"
    assert {:error, output} = Bloodier.Test.result(results, "past the end")
    assert output =~ "index 2 out of bounds"
    refute output =~ "backtrace"
    assert {:error, "Blood did not run" <> _} = Bloodier.Test.result(results, "gone")
  end

  test "Blood tests whose code broke since say why" do
    module = compile("Refused", "pub fn v() -> u8 { 2 }\ntest \"bad\" { assert v() == 2 }")
    Bloodier.Stage.write(module.__bloodier__().config)
    staged = Path.join(module.__bloodier__().config.stage, "user/src/native.blood")
    code = File.read!(staged)

    for {broken, code_name} <- [{"w() == 2", "unbound_name"}, {"1 == 1", "untyped_literal"}] do
      File.write!(staged, String.replace(code, "v() == 2", broken))
      results = Bloodier.Compiler.run_tests(module.__bloodier__().config)
      assert {:error, output} = Bloodier.Test.result(results, "bad")
      assert output =~ code_name
      assert output =~ "lib/sample.ex:6"
    end

    # An edit that failed and was undone leaves the same behind.
    assert Bloodier.Test.result(Bloodier.Test.run(module), "bad") == :ok
  end

  test "a struct gets the fields that Blood does not know, with their defaults" do
    alias Bloodier.Sample.Pin

    module =
      Sample.compile("Bloodier.CompileTest.Pins", "structs: [P: Bloodier.Sample.Pin]", """
      pub struct P { x: f64, y: f64 }
      pub fn flip(p: P) -> P { P { x: p.y, y: p.x } }
      """)

    assert module.flip(%Pin{x: 1.0, y: 2.0, label: "gone"}) == %Pin{x: 2.0, y: 1.0}
    assert inspect(module.flip(%{x: 1.0, y: 2.0})) =~ "%Bloodier.Sample.Pin{"

    # The struct is no Enumerable, and the message once crashed on that.
    error = assert_raise Bloodier.ArgumentError, fn -> module.flip(%Pin{x: 1, y: 2.0}) end
    assert Exception.message(error) =~ "Write 1.0"
  end

  test "an f32 that does not fit is refused, wherever it is" do
    module =
      Sample.compile("Bloodier.CompileTest.Narrow", """
      pub struct P { x: f32 }
      pub fn one(x: f32) -> f32 { x }
      pub fn many(xs: [f32]) -> u64 { xs.len() }
      pub fn field(p: P) -> f32 { p.x }
      pub fn maybe(x: Option<f32>) -> bool { x is .Some(_) }
      """)

    assert module.one(3.0e38) > 2.9e38

    for fun <- [&module.one/1, &module.many([&1]), &module.field(%{x: &1}), &module.maybe/1] do
      error = assert_raise Bloodier.ArgumentError, fn -> fun.(1.0e300) end
      assert Exception.message(error) =~ "a float that fits in 32 bits"
    end
  end

  test "types are named after those in Blood" do
    module =
      Sample.compile("Bloodier.CompileTest.Typed", """
      pub struct Point { x: f64, tag: Option<str> }
      pub enum Shape { Dot, Line(Point, Point), Box { side: u8 } }
      pub struct List { of: Vec<Shape> }
      pub enum Bad { Empty, Big(u64) }
      pub struct Lost {}
      pub fn load(l: List) -> Shape fails { Bad, Lost } { Shape.Dot }
      """)

    assert [%{spec: spec, types: types}] = module.__bloodier__().functions
    assert spec == "load(list_t()) :: {:ok, shape()} | {:error, bad() | :lost}"

    # `list()` is taken.
    assert Enum.sort(types) == [
             "bad :: :empty | {:big, non_neg_integer()}",
             "list_t :: %{:of => [shape()]}",
             "lost :: %{}",
             "point :: %{:x => float(), :tag => String.t() | nil}",
             "shape :: :dot | {:line, point(), point()} | {:box, %{:side => non_neg_integer()}}"
           ]
  end

  test "a lost library is built again, and those of other environments stay" do
    module = Sample.compile("Bloodier.CompileTest.Kept", "pub fn v() -> u8 { 1 }")
    %{library: library, config: config} = module.__bloodier__()
    dir = Path.join(:code.priv_dir(:bloodier), "native")
    refute module.__mix_recompile__?()

    # As if `dev` used another build of the same module, and nothing used a third.
    note =
      Path.join(
        Path.dirname(Mix.Project.build_path()),
        "bly_other/bloodier/libraries/#{config.name}"
      )

    File.mkdir_p!(Path.dirname(note))
    on_exit(fn -> File.rm_rf!(Path.join(Path.dirname(Mix.Project.build_path()), "bly_other")) end)
    [theirs, old] = for n <- [1, 2], do: "#{config.name}-#{String.duplicate("#{n}", 12)}.so"
    File.write!(note, theirs)
    for file <- [theirs, old], do: File.write!(Path.join(dir, file), "")

    File.rm!(Path.join(dir, library <> ".so"))
    assert module.__mix_recompile__?()

    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      Sample.compile("Bloodier.CompileTest.Kept", "pub fn v() -> u8 { 1 }")
    end)

    refute module.__mix_recompile__?()
    assert File.exists?(Path.join(dir, theirs))
    refute File.exists?(Path.join(dir, old))
    File.rm!(Path.join(dir, theirs))
  end
end
