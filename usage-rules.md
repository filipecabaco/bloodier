# Bloodier usage rules

Rules for writing Blood in Elixir modules with Bloodier. Blood is new and changes quickly, so
trust these rules and the compiler over what you remember. Every `blood` block below is compiled
by the test suite.

## Workflow

- Run `mix compile`. A `Bloodier.CompileError` lists problems with `file:line:column`, a code in
  brackets, the source line and usually a `fix:`. Apply all the fixes before you compile again. Syntax
  errors hide the errors of the next kind, so a second list is normal.
- To look something up, go to `_build/dev/bloodier/<module>` after a compile and run `blood`:
  `blood guide std` lists the standard library, `blood map std.text --sig` lists what a namespace has,
  and `blood show std.text.join` prints one definition. `map --sig` may print function types in an older
  form, `|A| -> B`. Write `A -> B`.
- Put `test "..." { assert ... }` blocks beside the code, and run them through ExUnit with
  `use Bloodier.Test, module: MyApp.Native`.

## A whole module

```elixir
defmodule MyApp.Words do
  use Bloodier, otp_app: :my_app, structs: [Top: MyApp.Words.Top]

  defmodule Top do
    defstruct [:word, :count]
  end

  ~B"""
  pub struct Top { pub word: str, pub count: u64 }

  /// The word that is used most.
  pub fn top(text: str) -> Option<Top> {
      let counts: Map<str, u64> = Map.new()
      for w in text.split(" ") { counts.update_or_insert_str(w, { => 1 }, { mut n => n += 1 }) }
      let best: Option<Top> = .None
      for (word, count) in counts.entries() {
          let better = if best is .Some(b) { count > b.count } else { true }
          if better { best = .Some(Top { word: word.clone(), count }) }
      }
      best
  }

  test "counts" { assert top("a b a") is .Some(_) }
  """
end

MyApp.Words.top("a b a")  #=> %MyApp.Words.Top{word: "a", count: 2}
```

`structs:` names the Elixir struct for a Blood struct. It needs every field of the Blood one, and its other
fields get their defaults. Without `structs:` Elixir gets a map. A module can have several `~B`: they are joined.

## Blood in one minute

- No imports: write full paths, such as `std.text.join`.
- `let` bindings can be reassigned. Give a number a type when nothing else does: `let n: u64 = 0`.
- No `as` casts: use `.to_f64()`, `.to_u64()` and so on. Indexes are `u64`.
- One statement per line. The last expression is the result.
- Parameters are read-only borrows. To keep or return one, copy it: `.clone()` for a `str` or a struct,
  `.to_vec()` for a slice, `.to_owned()` for a `view str`.
- `needs` and `fails` come after the return type: `pub fn f(p: str) -> str needs { std.sys.Fs } fails { E }`.
- `f()?` passes a failure on. `try { f()? } catch { E.Empty => 0 }` handles it.
- `Option<T>` is `.Some(v)` or `.None`. `opt ?? 0` gives a default, and `if opt is .Some(v) { .. }` unpacks it.
- Closures are `{ x => x + 1 }`, `{ a, b => a + b }`, or `{ => 0 }` without parameters. To change what is
  passed in, write `{ mut n => n += 1 }`.
- Loop over a list with `for x in xs`, over numbers with `for i in 0..n`, over a map with
  `for (k, v) in m.entries()`.
- Lists come from `[x * 2 for x in xs]`. Sort with `ys.sort_by({ a, b => a.cmp(b) })` on a `Vec` of your own.
- Text: `"a ${n} b"` puts values in.
- Not there: `**`, `.sum()`, `.iter()`, `let mut`, `::`, and `.map()` on a slice such as `[f64]`. Write a loop. Mathematics is in
  `std.f64`, as in `std.f64.sqrt(x)`.

```blood
pub enum PriceError { Bad(str) }

pub fn price(text: str) -> f64 fails { PriceError } {
    try { std.num.parse_f64(text)? } catch { std.Malformed { .. } => fail PriceError.Bad(text.clone()) }
}

/// The valid prices, highest first.
pub fn prices(texts: [view str]) -> Vec<f64> {
    let found: Vec<f64> = []
    for t in texts {
        let p = try { price(t.to_owned())? } catch { PriceError.Bad(_) => -1.0 }
        if p >= 0.0 { found.push(p) }
    }
    found.sort_by({ a, b => b.cmp(a) })
    found
}

pub fn labels(stock: Map<str, u64>) -> Vec<str> {
    let out: Vec<str> = []
    for (name, n) in stock.entries() { out.push("${name}: ${n}") }
    out
}

pub fn distance(x: f64, y: f64) -> f64 { std.f64.sqrt(x * x + y * y) }
```
- `pub fn` is what Elixir can call. Everything else stays private.

## Choose signatures that avoid copies

| Data | Take | Why |
|---|---|---|
| numbers, read only | `[f64]` | read in place; `Vec<f64>` copies, and Bloodier warns |
| binary, read only | `[u8]` or `str` | read in place (`str` is also checked as UTF-8) |
| strings, read only | `[view str]` | views of one copy; `[str]` and `Vec<str>` copy each string. Copy one out with `.to_owned()` |
| binary or numbers, same size out | `mut data: [u8]`, no return type | edits one fresh copy, which Elixir gets back |

```blood
pub fn sum(xs: [f64]) -> f64 {
    let total: f64 = 0.0
    for x in xs { total += x }
    total
}

pub fn upcase(mut text: [u8]) {
    for i in 0..text.len() {
        let b = text[i]
        text[i] = if b >= 97 && b <= 122 { b - 32 } else { b }
    }
}
```

## Write loops the compiler can speed up

- To transform bytes, assign by index into a buffer that already has its size, as above. Building
  the result with `push` or a comprehension was 10 times slower on 1 MB.
- Assign on every pass, `x[i] = if c { a } else { b }`. Assigning only inside the `if` was 5 times
  slower, because it cannot use SIMD.
- Count with `update_or_insert_str`, which clones a key only the first time:

```blood
pub fn frequencies(words: [view str]) -> Map<str, u64> {
    let out: Map<str, u64> = Map.new()
    for w in words { out.update_or_insert_str(w, { => 1 }, { mut n => n += 1 }) }
    out
}
```

- To join strings, take `[view str]`, make a `Vec.with_capacity<u8>` of the full size and add each with
  `push_bytes`. `std.text.join` needs a `Vec<str>`, so each string is copied first.
- Arithmetic traps on overflow. In a hot loop where wrapping is what you want, put
  `@overflow(wrap)` on the function. It took 40% off an integer loop. It also hides real overflows.

## Keep values in Blood between calls

If a value is costly to build and used many times, such as a compiled regex or a large table, list
its type in `refs:`. Elixir gets a `reference()`, and the value is freed when no process holds it.
Keeping a compiled regex made a one-line match about 70 times faster than compiling it each time.

```elixir
use Bloodier, otp_app: :my_app, deps: ["regex"], refs: ["regex.Matcher", :Counter]
```

```blood
pub struct Counter { n: i64 }
pub fn counter() -> Counter { Counter { n: 0 } }
pub fn bump(mut c: Counter, by: i64) -> i64 {
    c.n += by
    c.n
}
```

- Take the type plainly to read it, or as `mut` to change it. Never as `move`.
- One `mut` anywhere puts every call on that type behind a lock. For data that many processes read,
  write no `mut` function at all. Then reads take no lock and get faster with more processes.
- A result can hold the type anywhere, as in `Vec<Counter>`, and Elixir gets a reference for each. A
  function that `fails` returns `{:ok, reference}`.
- An argument that holds references inside a list, map, struct or `Option` takes them as
  `bloodier.Ref<T>`, read with `r.with { v => .. }`. If any function takes the type as `mut`, write
  `bloodier.RefMut<T>` and `r.with { mut v => .. }`. Do not keep either after the call.
- Check inputs and use `fails` before changing a value. If a call traps while it holds the lock, the
  values it had locked are lost, and later calls with them trap too.
- A reference works only on the node, and in the build of the module, that made it. Do not store or
  send it elsewhere. Make a new one after a recompile.

```blood
pub fn counters(n: u64) -> Vec<Counter> { [counter() for i in 0..n] }

pub fn total(cs: [bloodier.RefMut<Counter>]) -> i64 {
    let t: i64 = 0
    for c in cs { t += c.with { mut v => v.n } }
    t
}
```

## Call Elixir from Blood

A parameter with a function type takes an Elixir function: `f: i64 -> i64`, `f: (str, u64) -> bool`,
`f: () -> str`, or `-> ()` to ignore the result.

```blood
pub fn first_line(text: str, wanted: str -> bool) -> Option<str> {
    for line in text.split("\n") {
        if wanted(line) { return .Some(line.clone()) }
    }
    .None
}
```

- The function runs in the process that made the call, so `self()` and the process dictionary work.
- Each call back costs about 3 µs in a NIF and 8 µs in a port. Pass a list, not one item at a time.
- If the function raises, the Blood code stops there, and Elixir sees the exception it raised.
- Do not set `schedule:` on such a function. It has a thread of its own.
- A function cannot return a slice or a reference, and cannot be passed along with a value kept in Blood
  that can change. Use two calls instead.

## Choose where the code runs

- NIF, the default: small, frequent calls to code you trust. A stack overflow or a fault in C code ends
  the VM.
- `port: true`: deep recursion, C code, untrusted input, or calls that need a time or memory limit. Add
  the module to your supervisor's children. A call costs 8 to 12 µs, and its data is copied. No `refs:`.
  Limits: `timeout:` (60 s unless set), `queue_timeout:`, `max_queue:`, `max_memory:`, `max_reply:`, and
  `max_calls:` to replace a process regularly. `Bloodier.Port.status(module)` says how busy it is, and
  `Bloodier.Telemetry` lists the events it sends.
- `port: true, state: :Index`: long-running work around a value that is slow to make. One `pub fn` returns
  `Index` and makes it when a process starts. Give its arguments in the supervisor:
  `{MyApp.Search, start: ["path"]}`. Other functions take `i: Index` as their first parameter, and Elixir
  calls them without it.
  - Reading only: any `size:`, and each process has its own copy in memory.
  - Changing it, with `mut i: Index`: `size: 1` only. A trap, crash or timeout makes the value anew from
    `start:`, so changes are lost. Keep what must survive in Elixir or on disk.
- `use Bloodier.Program`: code with a `pub fn main`, or an installed program given as `path:`. Call
  `run(args, input: ..)` for small output and `stream(args, input: ..)` for large.
- `allow: [:threads]`, with `needs { std.tasks.Tasks }` and `std.tasks.par_map_dynamic(xs, 1024, { x => .. })`,
  uses every core in a NIF or a port. It pays off for work of a millisecond or more. In a program, wrap
  the call inside `main` in `provide { std.tasks.PoolTasks } { .. }` instead of adding it to `needs`.

## Return failures, do not trap

A trap raises `Bloodier.TrapError` and can leak that call's memory. Use `fails` for anything a
caller can cause. It becomes `{:ok, value}` or `{:error, reason}`.

```blood
pub enum MeanError { Empty }

pub fn mean(xs: [f64]) -> f64 fails { MeanError } {
    if xs.len() == 0 { fail MeanError.Empty }
    let total: f64 = 0.0
    for x in xs { total += x }
    total / xs.len().to_f64()
}

pub fn at(xs: [u64], i: u64) -> Option<u64> {
    if i < xs.len() { .Some(xs[i]) } else { .None }
}
```

## Calling from Elixir

- Floats must be floats: `1.0`, not `1`.
- `[u8]` and `Vec<u8>` are binaries, never lists.
- Structs are maps with atom keys. Enums are `:name`, `{:name, a, b}` or `{:name, %{field: a}}`.
- Give calls that run longer than about 1 ms `nifs: [name: [schedule: :dirty_cpu]]`. If only large arguments take
  that long, use `schedule: {:dirty_cpu, above: 16_384}`: bytes of a binary, or items of a list or map.
- Set `max_steps:` when input decides how long a loop runs. It cannot be combined with
  `allow: [:threads]`: use a port with `timeout:` there.
- Allow only the services the code needs, such as `allow: [:fs]`. Do not add one just to silence an
  error: `:not_allowed` may mean the code does something it should not.
- Run C code and code that reads hostile input with `port: true`. A NIF has no sandbox. A port limits the
  damage of bugs. For code that someone hostile wrote, add a container or virtual machine around it.
- With `allow: [:fs]` in a port, list what it needs: `port: [files: [read: ["priv/data"]]]`.

## Runtime errors

- `Bloodier.ArgumentError`: `at:` shows the part that does not fit, such as `u.tags[1]`. `{1}` is a
  tuple element, counted from 0.
- `Bloodier.TrapError`: match on `reason`, for example `:bounds_check`, `:integer_overflow` or
  `:step_budget_exceeded`.
- `Bloodier.PortError`: a port gave no answer. Match on `reason`: `:timeout`, `:memory`,
  `{:exit, status}`, `{:reply_too_large, limit}`, `:queue_timeout`, `:overloaded` or `:not_started`. Except
  for the last, the next call works.
- `ArithmeticError`: a result was NaN or infinite.
