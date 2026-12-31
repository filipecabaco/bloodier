# What Bloodier cannot do

## Types

| Not supported | Instead |
|---|---|
| Any Elixir term, as Rustler's `Term` | an enum with a variant for each shape you expect |
| Integers over 64 bits | text, or a binary |
| Tuples of changing size, improper lists | a list, or an enum |
| Atoms chosen at run time | an enum; atoms come from its variants |
| Pids, ports, functions as results | keep them in Elixir |
| Recursive types | a flat list of nodes, with indexes |
| `Option<Option<T>>` | an enum, since both levels would be `nil` |
| Generic functions | one `pub fn` for each type |

An integer is not taken for a float: pass `1.0`. A map with extra keys is accepted for a struct, and the
extra keys are ignored.

## NIFs

- There is no sandbox. The code shares the VM's memory.
- A call cannot be stopped from outside. One that never ends keeps its scheduler for good, and once all
  schedulers are taken, the node hangs. `max_steps:` limits it; a port has `timeout:`.
- A trap leaks the memory that its call owned: 2,000 traps in calls that each held 400 KB left 816 MB behind. Rust
  frees it. Where bad input is common, check it first and `fail`, or use a port.
- `max_steps:` cannot be used with `allow: [:threads]`, since each thread would have a budget of its own.
- A NIF cannot send messages on its own, or wait for a socket. It can call a function you give it.
- After a hot code upgrade, references made by the old version are refused.

### What ends the VM, and what does not

| In a NIF | Bloodier | Rustler |
|---|---|---|
| Index out of bounds, overflow, division by zero | `Bloodier.TrapError` | an exception |
| Endless loop | `Bloodier.TrapError` with `max_steps:` | holds the scheduler for good |
| Endless recursion | ends the VM, unless `max_steps:` comes first | ends the VM |
| A fault in C or `unsafe` code | ends the VM | ends the VM |

In a port, all of these end one process at most, and the caller gets an error.

### Recursion and `max_steps:`

Each call of a function counts as a step, so a budget ends endless recursion if it runs out before the stack
does. The stack is about 8 MB, and how fast it fills depends on the variables of the function:

| Stack for each level | Ends with an error | Ends the VM |
|---|---|---|
| Little | `max_steps: 100_000` | `max_steps: 1_000_000` |
| 1 KB | `max_steps: 10_000` | `max_steps: 100_000` |
| 8 KB | `max_steps: 1_000` | `max_steps: 10_000` |

So `10_000` is right for most recursive functions. Bloodier warns about a NIF that can call itself and has no
budget. It goes by the names in your code, so it does not see recursion through methods or function values. If
the depth comes from input you do not control, use a loop with a list of what is left to do, or `port: true`.

## Ports

- Arguments and results are copied, and a call costs 10 to 13 µs.
- One process runs one call at a time.
- Nothing is sent to Elixir outside of a call.
- On macOS, a process that detaches itself twice, as daemons do, outlives its port. The default sandbox does not
  let it start any. On Linux those are found and ended too.

## Platforms

macOS 15 on Apple silicon, and Linux on 64-bit ARM and x86-64. No Windows, Intel Macs, 32-bit ARM or RISC-V.
