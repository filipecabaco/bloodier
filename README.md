<img src="https://filipecabaco.github.io/bloodier/logo.svg" alt="" width="72">

# Bloodier

Run [Blood](https://blood-lang.org) from Elixir: as NIFs written inline in your modules, in processes of
their own, or as whole programs. Or make a Blood program a node of your Elixir cluster.

```elixir
defmodule MyApp.Native do
  use Bloodier, otp_app: :my_app

  ~B"""
  /// The mean of a list of numbers.
  pub fn mean(xs: [f64]) -> f64 {
      let total: f64 = 0.0
      for x in xs { total += x }
      total / xs.len().to_f64()
  }

  test "mean of two" { assert mean([1.0, 3.0]) == 2.0 }
  """
end

MyApp.Native.mean([1.0, 3.0])  #=> 2.0
```

**Unofficial.** An independent project, not made or endorsed by the Blood or Elixir teams.

**Experimental.** Blood is pre-alpha and promises no compatibility before 1.0. Tested with Blood 0.0.28.
The [website](https://filipecabaco.github.io/bloodier) has a tour and a comparison with Rustler.

## Setup

1. Install Blood, in the version that Bloodier was tested with:

   ```sh
   curl -fsSL https://blood-lang.org/install.sh | sh
   blood toolchain install 0.0.28
   ```

2. Have a C compiler. On macOS that is `xcode-select --install`. On Linux, Blood also needs `clang` 16 or
   newer and `lld`: `apt-get install clang lld`.

3. Add the dependency:

   ```elixir
   {:bloodier, "~> 0.0.2"}
   ```

   For what is not released yet, use `{:bloodier, github: "filipecabaco/bloodier"}`.

4. Add `/priv/native/` to `.gitignore`. It holds what gets built.

Then paste the module above into your project and run `mix test` or `iex -S mix`. Bloodier looks for `blood` in
`BLOODIER_BLOOD`, `config :bloodier, blood: path`, `PATH`, then `~/.blood/bin`.

It needs Elixir 1.18 and OTP 26 or newer, on macOS 15 with Apple silicon, or on Linux, 64-bit ARM or x86-64.

## Guides

- [Deploying](guides/deploying.md): releases, Docker, processor types, Nerves
- [Clusters](guides/clusters.md): a Blood program as a node beside your Elixir nodes, found with libcluster
- [Finding problems](guides/debugging.md): traps, crashes, slow calls, memory
- [Publishing a package](guides/packaging.md) that needs no compiler to install
- [What Bloodier cannot do](guides/limits.md)
- [usage-rules.md](usage-rules.md): how to write Blood that is fast and correct, for people and coding agents

## Features

- **Inline or a separate project.** Use `~B`, or `crate: "native/thing"` for a Blood package.
- **Access must be allowed.** Code that uses files or the network does not compile without
  `allow: [:fs]` or `allow: [:net]`. C code in a crate needs `allow: [:ffi]`.
- **Step budgets.** `max_steps: 1_000_000` turns an endless loop into a `Bloodier.TrapError`.
- **Errors that say what to do.** Line and column in the `.ex` file, and usually a fix. Errors of one kind come
  all at once: first syntax, then names and types, then what Elixir cannot call. A wrong argument names the
  part that does not fit, such as `u.tags[1]`.
- **Edit in place.** `pub fn invert(mut data: [u8])` edits one fresh copy and returns it.
- **Keep values between calls.** `refs: ["regex.Matcher"]` leaves a compiled regex or a large table in
  Blood and gives Elixir a reference, like Rustler's resources. No locks or wrapper types to write.
  References work on their own and inside lists, maps and structs.
- **Call Elixir from Blood.** A parameter such as `f: str -> bool` takes an Elixir function. It runs in
  the process that made the call, and may raise.
- **Read lists of strings cheaply.** `[view str]` gives Blood views of one copy, not a copy of each string.
- **Use all cores.** `allow: [:threads]` turns on Blood's parallel loops.
- **Made for coding agents.** `usage-rules.md` ships in the package, and its examples are tested.
- **Blood tests in ExUnit.** `use Bloodier.Test, module: MyApp.Native`.
- **Logs and metrics.** A lost process is logged, calls to ports send `:telemetry` events, and in dev and test
  a NIF that holds a scheduler too long is reported.

`Bloodier` documents every option.

## Four ways to run Blood

| | Add | A call costs | If the code crashes |
|---|---|---|---|
| NIF | nothing, it is the default | 0.02 to 0.03 µs | a trap raises; a stack overflow or a fault in C ends the VM |
| Port | `port: true` | 8 to 12 µs | the caller gets a `Bloodier.PortError` |
| Program | `use Bloodier.Program` | starting a program | you get its exit status |
| Node | the `erl_dist` package to a Blood program | about 40 µs on one machine | callers exit with `:noconnection`, as with any node |

**A port** runs the same module, with the same functions, in separate system processes. A call may take a minute
unless `timeout:` says otherwise, memory can have a limit, and the operating system blocks what `allow:` does
not list. `files:` narrows `allow: [:fs]` to the files and folders you name.

```elixir
defmodule MyApp.Parser do
  use Bloodier, otp_app: :my_app, port: [size: 4, timeout: 1_000]
  ~B"..."
end

children = [MyApp.Parser]
```

A port can also keep a value for as long as its process lives, such as an index that is slow to load.
`state:` names its type. The function that returns that type runs when a process starts, and again if the
process has to be replaced. Functions that take the type first get the value, and Elixir leaves it out.

```elixir
defmodule MyApp.Dictionary do
  use Bloodier,
    otp_app: :my_app,
    allow: [:fs],
    port: [size: 4, files: [read: "words.txt"]],
    state: :Dictionary

  ~B"""
  pub struct Dictionary { lines: Map<str, u64> }

  pub fn load(path: str) -> Dictionary needs { std.sys.Fs } fails { std.sys.IoError, std.Malformed } {
      let lines: Map<str, u64> = Map.new()
      let n: u64 = 0
      for word in std.sys.Fs.read_text(path)?.split("\n") {
          n += 1
          lines.insert(word.clone(), n)
      }
      Dictionary { lines: move lines }
  }

  pub fn line(d: Dictionary, word: str) -> u64 { d.lines.get_view(word) ?? 0 }
  """
end

children = [{MyApp.Dictionary, start: ["words.txt"]}]

MyApp.Dictionary.line("word777")  #=> 777
```

**A program** has a `main`, or is one you already have. Input and output stream at the pace of the slower
side, and the program is killed when its caller ends.

```elixir
defmodule MyApp.Sort do
  use Bloodier.Program, otp_app: :my_app, path: "/usr/bin/sort"
end

MyApp.Sort.run(["-n"], input: ["10\n", "9\n"])  #=> {"9\n10\n", 0}
```

**A node** is a Blood program on a machine of its own, which needs no Erlang. It speaks Erlang's distribution
protocol, so your Elixir nodes find it with [libcluster](https://hexdocs.pm/libcluster) and talk to its processes
as to any other. It can call, message and watch yours too, and join `:pg` groups.

```blood
let node = erl_dist.Node.start(erl_dist.Settings { name: "words@10.0.0.7", gossip: .Open })?
```

```elixir
GenServer.call({:words, :"words@10.0.0.7"}, "to be or not to be")
#=> %{"be" => 2, "not" => 1, "or" => 1, "to" => 2}
```

[Clusters](guides/clusters.md) has the whole program, and what such a node cannot do.

`Bloodier.Port` and `Bloodier.Program` have the details, and
[examples](https://github.com/filipecabaco/bloodier/tree/main/examples) has a module or program for each.

## Speed

Time against the same functions in Rustler, each written for speed (`bench/`, Apple M5 Pro, any-CPU builds,
overflow checks on in both). Below 1 means Bloodier was faster:

| | |
|---|---|
| Faster, 0.60 to 0.93 | adding two integers, scaling 10,000 maps, splitting and joining text, counting words, four regex tests |
| Equal, within 3% | xor over a 1 MB binary, a kept regex |
| Slower | a kept table and a kept counter (1.06), summing 100,000 floats (1.11), an integer loop (1.15), upcasing a 1 MB binary (1.37) |
| Much slower | one regex, `[5-9][0-9][0-9]ms` (5.3), where Blood's regex engine is the cause |

The geometric mean of the seventeen is 0.99, so on average the two are level.

A kept table that 18 processes read at once took 0.7 of Rustler's time per read: reads scale with the processes.

What it costs to get to native code and back (`bench/modes.exs` and `bench/build.exs`). Where Rustler has no such
feature, the Rust version is what you would write yourself:

| | Bloodier | Rust |
|---|---|---|
| A small call to a function that may get a large input | 0.02 µs, `above:` | 6.4 µs, `DirtyCpu` |
| The same from 16 processes at once | 0.17 µs | 83 µs |
| A NIF that can call Elixir functions, and each call | 6.2 µs and 2.9 µs | 11.6 µs and 3.3 µs |
| A process outside the VM | 8.0 µs, sandboxed, with limits (12 if each call is from a new process) | 5.9 µs, a plain program and GenServer |
| A million numbers on 18 cores | 14.7 ms | 12.8 ms |
| From an edit to its result | 1.1 s | 1.1 s |
| The first build | 5.3 s | 4.7 s |

[usage-rules.md](usage-rules.md) says how to write Blood that runs this fast.

## Shipping binaries

```sh
mix bloodier.package MyApp.Native --targets all --formats tar_gz,so
```

Upload the files, add `priv/bloodier` to your package's `:files`, and set
`precompiled: [base_url: "https://..."]`. Or build with `--bundle` and set `precompiled: :bundled` to
ship them inside the package. Users then need neither Blood nor a C compiler.

A file that does not match its checksum stops the build. If the Blood source changed since the
binaries were made, Bloodier warns and builds from source. `BLOODIER_BUILD=1` always builds from source.

Linux targets build from any machine with `zig` installed (or `BLOODIER_ZIG` set). macOS needs a Mac.
The `static` format for Linux also needs `llvm-objcopy` (`brew install llvm`).

## Limits

[What Bloodier cannot do](guides/limits.md) lists the types and platforms that are missing. Also good to know:

- `refs:` does not work with `port:`; use `state:`, which keeps one value per process. If a call traps while
  changing a reference's value, that value can no longer be used. Changes to a port's state are lost when
  its process is replaced.
- An Elixir function cannot return a reference to Blood, or be passed along with a value that can change.
  If it raises inside a NIF, the memory Blood owned at that point leaks.
- A NIF has no sandbox and cannot get one, because it shares the VM's memory. There, `allow:` is checked by
  the compiler, and C code from `allow: [:ffi]` can do anything. In a port the operating system enforces it
  as well. `Bloodier.Port` says what each entry opens.
- A port contains bugs, bad input and faults in C code. It is one wall, around a young compiler: for code that
  someone hostile wrote, put a container or virtual machine around it too.
- In a port, `allow: [:fs]` without `files:` opens every file the VM's user can read or write.
- Programs cannot be precompiled, and no sandbox applies to them.
- `max_steps:` cannot be combined with `allow: [:threads]`.
- The port sandbox is tested on macOS, and on Linux on arm64 and x86-64.
- A returned `Vec<u8>` is copied once. `[u8]` and `str` arguments are read in place.
- In a NIF, a trap leaks the memory its call owned, and a stack overflow kills the VM. A port has neither
  problem.
- A NIF that can call itself and has no `max_steps:` gets a warning. [Limits](guides/limits.md) has the measurements
  behind that.
- Functions run on a normal scheduler unless they do I/O. Give long ones `nifs: [name: [schedule: :dirty_cpu]]`.
  If they are long only for large arguments, `{:dirty_cpu, above: 16_384}` keeps the small calls fast.

## What is written in Blood

What stands between Erlang and your code is Blood as well: the NIF glue, the program behind a port, and
`erl_dist`, with its own epmd client and AES for gossip. C is left in two places, about 700 lines: the launcher, and
the code that switches on the sandbox. Both act between `fork` and the start of a program, where no language runtime can be up yet, and both
must hold when the Blood code does not. A C compiler also links the result.

## Compared with others

| | Bloodier | Rustler | Zigler |
|---|---|---|---|
| Language | Blood, pre-alpha | Rust, stable | Zig, before 1.0 |
| Code inside the Elixir module | yes | no | yes |
| Stubs, specs and docs in Elixir | generated | stubs by hand | generated |
| Memory errors | ruled out by the compiler | ruled out by the compiler, outside `unsafe` | possible, some found at run time |
| Access to files and network must be allowed | yes | no | no |
| Same code in a sandboxed process | `port:` | no | no |
| Calls Elixir functions and waits | yes | no | not documented |
| Looks for leaked memory | no | not needed, mostly | `leak_check:` |
| Precompiled libraries | built in | `rustler_precompiled` | `zigler_precompiled`, and a guide |

For production today, choose Rustler.

Other ways to use Blood from Elixir:

- [Bloodlet](https://github.com/mjrusso/bloodlet) and [Bloodline](https://github.com/mjrusso/bloodline) split the
  work in two packages, for NIFs and for ports. They can do some things Bloodier cannot, such as a port that
  sends events at any time.
- [blood_nif](https://github.com/dl-alexandre/blood_nif) and [hema](https://github.com/pinatasoftware/hema) bind
  separate Blood packages. blood_nif's design notes informed two choices here: pinning the library at load,
  and putting a content hash in its file name.

## Licence

MIT, see [LICENSE](LICENSE).
