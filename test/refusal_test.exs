defmodule Bloodier.RefusalTest do
  # What does not compile, and the way out that the error gives.
  use ExUnit.Case, async: true

  import Bloodier.Sample, only: [assert_refused: 2, define: 2, define: 3]

  @v "pub fn v() -> u8 { 1 }"
  @p "pub struct P { x: u8 }\npub fn f(p: P) -> u8 { p.x }"

  test "options" do
    assert_refused(__MODULE__, [
      {"Schedule", "nifs: [v: [schedule: :fast]]", @v,
       message: "unknown schedule :fast", fix: "dirty_cpu"},
      {"AboveNone", "nifs: [v: [schedule: {:dirty_cpu, above: 9}]]", @v,
       message: "v takes no binary, list or map", fix: "schedule: :dirty_cpu"},
      {"AboveZero", "nifs: [v: [schedule: {:dirty_cpu, above: 0}]]", @v,
       message: "unknown schedule", fix: "above: 16_384"},
      {"Struct", "structs: [Nope: URI]", "pub struct P { x: u8 }\npub fn f(p: P) -> u8 { p.x }",
       message: "`structs:` names Nope", fix: "the structs in use are: P"},
      {"State", "port: true, state: [1]", @v,
       message: "`state:` cannot be [1]", fix: "state: :Index"},
      {"RefNone", "refs: [:Nope]", @v,
       message: "names Nope", fix: "declare it in the Blood code"},
      {"RefFar", "refs: [:Zzz]", "pub struct Table { n: u8 }\n#{@v}",
       message: "names Zzz", fix: ~s|use one of ["Table"]|},
      {"Both", ~s|crate: "test/native/stats"|, @v,
       message: "both ~B and `crate:`", fix: "drop `crate:`"},
      {"Cap", "allow: [:disk]", "", message: "unknown capability :disk"},
      {"Opt", "alow: []", "", message: "unknown option :alow", fix: "did you mean :allow?"},
      {"Nif", "nifs: [nope: []]", @v, message: "there is no `pub fn nope`"},
      {"NifKey", "nifs: [v: [max_step: 5]]", @v,
       message: "unknown option for v in `nifs:`", fix: "did you mean :max_steps?"},
      {"NifList", "nifs: [v: :dirty_cpu]", @v, fix: "nifs: [v: [schedule: :dirty_cpu]]"},
      {"NifMap", "nifs: %{v: 1}", @v, fix: "list options per function"},
      {"Steps", "max_steps: 0", @v, fix: "whole number above 0"},
      {"Pre", "precompiled: true", @v, message: "cannot be true", fix: "use `:bundled`"},
      {"PreBundle", "precompiled: :bundle", @v, fix: "use `:bundled`"},
      {"PreUrl", "precompiled: [url: \"x\"]", @v, message: "unknown `precompiled:` option :url"},
      {"PreNone", "precompiled: [format: :so]", @v, fix: "base_url:"},
      {"StepsLoop", "allow: [:threads], max_steps: 9",
       "pub fn f() -> u8 needs { std.tasks.Tasks } { 1 }",
       message: "parallel loops would all finish first", fix: "nifs: [f: [max_steps: nil]]"},
      {"NotStruct", "structs: [P: Enum]", @p, message: "which is not a struct"},
      {"Lacks", "structs: [P: URI]", @p, message: "URI has no field for `x` of P"},
      {"Odd", "structs: [P: Bloodier.Sample.Odd]", @p, message: "cannot be filled in"},
      {"PortOpt", "port: [tiemout: 5]", @v, fix: "did you mean :timeout"},
      {"PortSize", "port: 4", @v, fix: "use `port: true`"},
      {"PortRefs", "port: true, refs: [:N]", @v, message: "`refs:` does not work with `port:`"}
    ])
  end

  test "crates" do
    assert_refused(__MODULE__, [
      {"NoCode", "", nil, message: "has no Blood code", fix: "~B sigil"},
      {"NoCrate", ~s|crate: "test/none"|, nil,
       message: "no package.blood with a name in test/none", fix: "create one there"},
      {"Deps", ~s|crate: "test/native/stats", deps: ["regex"]|, nil,
       message: "inline code only", fix: "package.blood of the crate"}
    ])

    error =
      assert_raise Bloodier.CompileError, fn ->
        define("Bloodier.RefusalTest.NoApp", "Bloodier")
      end

    assert [%{message: "`otp_app:` is missing" <> _, fix: fix}] = error.diagnostics
    assert fix =~ "write `otp_app: :bloodier`, which is the `app:` in your mix.exs"

    error =
      assert_raise Bloodier.CompileError, fn ->
        define(
          "Bloodier.RefusalTest.OtherApp",
          "Bloodier, otp_app: :mine",
          "pub fn v() -> u8 { 1 }"
        )
      end

    assert [%{message: "`otp_app: :mine` is not this application" <> _, fix: ^fix}] =
             error.diagnostics
  end

  test "signatures" do
    assert_refused(__MODULE__, [
      {"None", "", "fn v() -> u8 { 1 }",
       code: :no_functions, message: "nothing to call", fix: "`pub fn`"},
      {"TakesResult", "", "pub fn f(r: Result<u8, str>) -> u8 { 1 }",
       code: :unsupported_type, message: "only as a return type", fix: "`Option`"},
      {"Slice", "", "pub fn f(xs: [u8]) -> [u8] { xs }",
       code: :unsupported_type, message: "borrowed slice", fix: ".to_vec()"},
      {"Inside", "", "pub fn f(t: (bool, [u8])) -> bool { t.0 }",
       code: :unsupported_type,
       message: "the slice `[u8]` inside another type",
       fix: "write `Vec<u8>` there"},
      {"InsideFn", "", "pub fn f(g: |[[f64]]| -> ()) { }",
       code: :unsupported_type,
       message: "the slice `[f64]` inside another type",
       fix: "write `Vec<f64>` there"},
      {"Recursive", "", "pub struct T { kids: Vec<T> }\npub fn f(t: T) -> u64 { t.kids.len() }",
       code: :unsupported_type, message: "T is recursive", fix: "flat list of nodes"},
      {"Part", "", "pub struct S { f: std.SlotMap<u8> }\npub fn f(s: S) -> u8 { 1 }",
       code: :unsupported_type,
       message: "S has a part Bloodier cannot convert",
       fix: ~s|refs: ["S"]|},
      {"Returns", "", "pub fn f() -> fn(i64) -> i64 { |x| x }",
       code: :unsupported_type, message: "unsupported type near", fix: "concrete type"},
      {"Need", "",
       "pub service Mine { fn go() -> u8 }\npub fn f() -> u8 needs { Mine } { Mine.go() }",
       code: :not_allowed,
       message: "f needs Mine, which Bloodier cannot provide",
       fix: "use one of: std.sys.Clock"},
      {"Reserved", "", "pub fn end() -> u8 { 1 }",
       code: :unsupported_name, message: "called end"},
      {"SameAtom", "", "pub enum E { AB, Ab }\npub fn f() -> E { E.AB }",
       message: "both AB and Ab would be :ab", fix: "rename one"},
      {"NilAtom", "", "pub enum E { Nil, One }\npub fn f(e: Option<E>) -> bool { true }",
       message: "both `.None` and `.Nil` would be nil", fix: "rename the variant Nil"},
      {"Generic", "", "pub fn f<T>(x: T) -> bool { true }", first: true},
      {"Mut", "", "pub fn f(mut x: u8) -> bool { true }", code: :unsupported_mut},
      {"Nested", "", "pub fn f(x: Option<Option<u8>>) -> bool { true }", code: :unsupported_type}
    ])
  end

  test "references" do
    n = "pub struct N { n: i64 }\npub enum E { Bad(N) }\n"
    table = "pub struct Table { n: i64 }\npub fn n() -> i64 { 1 }"
    ref = &[code: :unsupported_ref, fix: &1]

    assert_refused(__MODULE__, [
      {"Moved", "refs: [:N]", n <> "pub fn f(move n: N) -> i64 { n.n }", ref.("drop `move`")},
      {"Taken", "refs: [:N]", n <> "pub fn f(ns: Vec<N>) -> u64 { ns.len() }",
       ref.("bloodier.Ref<N>")},
      {"Fails", "refs: [:N]", n <> "pub fn f(n: i64) fails { E } { fail E.Bad(N { n: n }) }",
       ref.("Result")},
      {"Locked", "refs: [:N]",
       n <> "pub fn g(mut n: N) { n.n += 1 }\npub fn f(n: bloodier.Ref<N>) { }",
       ref.("bloodier.RefMut<N>")},
      {"Plain", "refs: [:E]", n <> "pub fn f(n: bloodier.Ref<N>) { }", ref.(~s|refs: ["N"]|)},
      {"Typo", "refs: [:Tabel]", table, code: :unknown_type, fix: ~r/^did you mean "Table"\?$/},
      {"NotList", "refs: :Table", table, code: :bad_option, fix: "write it as"}
    ])
  end

  test "state" do
    s = "pub struct S { n: u64 }\n"
    start = "pub fn start() -> S { S { n: 1 } }\n"
    state = "port: true, state: :S"

    assert_refused(__MODULE__, [
      {"NoPort", "state: :S", s <> start, fix: "add `port: true`"},
      {"NoStart", state, s <> "pub fn f(s: S) -> u64 { s.n }", fix: "pub fn start"},
      {"Two", state, s <> start <> "pub fn other() -> S { S { n: 2 } }", fix: "drop `pub`"},
      {"Second", state, s <> start <> "pub fn f(n: u64, s: S) -> u64 { n }",
       fix: "first parameter"},
      {"Out", state, s <> start <> "pub fn f(s: S) -> Vec<S> { [] }", fix: "first parameter"},
      {"RefsAndState", "port: true, refs: [:S]", s <> start, fix: "use `state:`"},
      {"Starts", state, s <> "pub fn start(f: || -> u64) -> S { S { n: f() } }",
       fix: "take plain values"}
    ])
  end

  test "functions of Elixir" do
    counter = "pub struct C { n: i64 }\npub fn add(mut c: C) { c.n += 1 }\n"
    callback = &[code: :unsupported_callback, fix: &1]

    assert_refused(__MODULE__, [
      {"GivesSlice", "", "pub fn f(g: i64 -> [u8]) -> u64 { g(1).len() }",
       callback.("return a `Vec`")},
      {"Lock", "refs: [:C]", counter <> "pub fn f(c: C, g: i64 -> ()) { g(c.n) }",
       callback.("use two calls")},
      {"LockInside", "refs: [:C]",
       counter <> "pub fn f(c: Vec<bloodier.RefMut<C>>, g: i64 -> ()) { g(1) }",
       callback.("use two calls")},
      {"DirtyIo", "nifs: [f: [schedule: :dirty_io]]", "pub fn f(g: i64 -> ()) { g(1) }",
       callback.("drop")},
      {"Change", "",
       "pub struct P { n: i64 }\npub fn f(g: |mut P| -> ()) { let p = P { n: 1 }; g(mut p) }",
       code: :unsupported_type, fix: "concrete"},
      {"GivesRef", "refs: [:C]", counter <> "pub fn f(g: i64 -> bloodier.Ref<C>) { }",
       fix: "as an argument"}
    ])
  end

  test "mistakes in Blood code" do
    assert_refused(__MODULE__, [
      {"Bytes", "", "pub fn f(b: Vec<u8>) -> str { b }", first: true, fix: "std.text.from_utf8"},
      {"Index", "", "pub fn f(xs: [i64], i: i64) -> i64 { xs[i] }",
       first: true, fix: ".to_u64()"},
      {"Line", "", "pub fn f(a: i64) -> i64 { let b = a let c = b; c }",
       first: true, fix: "separate them with `;`"},
      {"Borrow", "", "pub fn f(xs: [i64]) -> i64 { xs[0] = 1; xs[0] }",
       first: true, fix: "work on a copy"},
      {"Method", "", "pub fn f(s: str) -> u64 { s.zzzzzz() }",
       first: true, fix: "blood guide std"},
      {"Name", "", "pub fn f() -> u64 { zq.go() }", first: true, fix: "in `deps:`"},
      {"Typo2", "", "pub fn f(total: i64) -> i64 { totl }",
       code: :unbound_name, fix: ~r/^did you mean `total`\?$/}
    ])
  end

  # Ways around `allow:`, that hide the need instead of declaring it. Each must be refused for
  # the reason given, not for some other mistake in the code.
  test "habits from other languages" do
    problem = fn code, fix -> [code: code, fix: fix] end

    assert_refused(__MODULE__, [
      {"HabitNone", "", "pub fn f() -> Option<u64> { None }", problem.(:unbound_name, "`.None`")},
      {"HabitSome", "", "pub fn f() -> Option<u64> { Some(1) }",
       problem.(:unbound_name, "`.Some(x)`")},
      {"HabitOk", "", "pub fn f() -> Result<u64, str> { Ok(1) }",
       problem.(:unbound_name, "`.Ok(x)`")},
      {"HabitErr", "", "pub fn f() -> Result<u64, str> { Err(\"\") }",
       problem.(:unbound_name, "`.Err(e)`")},
      {"HabitPow", "", "pub fn f(x: u64) -> u64 { x ** 2 }", problem.(:syntax_error, "no `**`")},
      {"HabitIter", "", "pub fn f(xs: [u64]) -> u64 { xs.iter().sum() }",
       problem.(:dot_call, "for x in xs")},
      {"HabitUpper", "", "pub fn f(s: str) -> str { s.to_upper() }",
       problem.(:dot_call, "ascii_upper_str")},
      {"HabitLess", "",
       "pub fn f(xs: Vec<u64>) -> Vec<u64> {\nlet ys = xs.clone()\nys.sort_by { a, b => a < b }\nys\n}",
       problem.(:type_mismatch, "`a.cmp(b)`")},
      {"HabitF32", "", "pub fn f(x: f64) -> f64 { std.f32.sqrt(x) }",
       problem.(:type_mismatch, "std.f64.sqrt")},
      {"HabitWide", "", "pub fn f(a: u32, b: u64) -> u64 { a + b }",
       [first: true] ++ problem.(:type_mismatch, "`.to_u64()`")},
      {"HabitViews", "", "pub fn f(xs: [view str]) -> Vec<str> { xs }",
       problem.(:type_mismatch, "x.to_owned() for x in xs")},
      {"HabitNeeds", "", "pub fn f() needs { std.sys.Clock } -> u64 { 1 }",
       problem.(:syntax_error, "return type comes first")},
      {"HabitView", "", "pub fn f(s: view str) -> str { s.to_owned() }",
       problem.(:unsupported_type, "take `str`")}
    ])
  end

  test "code cannot reach the system behind its signature" do
    read = "pub fn read(p: str) -> str needs { std.sys.Fs } { std.sys.Fs.read_text(p) ?? \"\" }"
    exists = "std.sys.Fs.exists(p) catch { _ => false }"
    hidden = &"pub fn f(p: str) -> bool {\n  #{&1}\n}"

    main =
      "main() -> bool { provide { std.sys.Host } { std.sys.Fs.exists(\"x\") catch { _ => false } } }"

    assert_refused(__MODULE__, [
      {"Declared", "", read,
       message: "read needs std.sys.Fs, but this module does not allow it", fix: "allow: [:fs]"},
      {"OtherCap", "allow: [:net]", read, fix: "allow: [:fs]"},
      {"HostInside", "", hidden.("provide { std.sys.Host } { #{exists} }"),
       first: true, code: :service_wiring},
      {"LiveInside", "", hidden.("provide { std.sys.SystemFs } { #{exists} }"),
       first: true, code: :service_wiring},
      {"LibcInside", "",
       hidden.("provide { std.os.Libc } { std.os.print(p) catch { _ => () } }\n  true"),
       first: true, message: "Ffi"},
      {"Undeclared", "", hidden.(exists), first: true, message: "std.sys.Fs"},
      {"PubMain", "", "pub fn #{main}", message: "`main` is a program root"},
      {"CallsMain", "", "fn #{main}\npub fn f() -> bool { main() }",
       message: "`main` is a program root"},
      {"Extern", "",
       "extern service C { fn getpid() -> i32 = \"getpid\" }\n" <>
         "pub fn f() -> i32 { provide { C } { C.getpid() } }",
       first: true, message: "cannot provide `C`: package does not declare capabilities `.Ffi`"}
    ])
  end
end
