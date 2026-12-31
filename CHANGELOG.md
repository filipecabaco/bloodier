# Changelog

## 0.0.2

- `schedule: {:dirty_cpu, above: 16_384}` sends only calls with a large argument to a dirty scheduler. Small ones
  stay on a normal one, where they are about nine times as fast, and more when many processes call at once.
- `erl_dist` copies messages less, and reads and writes many at once. A list of 100,000 integers comes back in less
  than half the time, and the node uses about a quarter less processor time.
- A call to a port takes about 8 µs, and took 13. The worker no longer starts a timer for each call, and watches a
  caller only once for all the calls it makes in a row.
- An edit of a module with `port:` no longer builds the sandbox again.

## 0.0.1

First version. Works with Blood 0.0.28, Elixir 1.18 and later, and OTP 26 and later.

- NIFs from inline `~B` code or a Blood package, with types, specs and docs taken from the Blood code.
- `port: true` runs the same functions in sandboxed processes, with limits on time, memory and queues.
- `erl_dist`, a Blood package that makes a program a node of an Erlang cluster. It works with libcluster and `:pg`.
- `Bloodier.Program` runs whole programs, in Blood or not.
- `refs:` keeps values in Blood between calls, and `state:` keeps one per process of a port.
- Blood code can call Elixir functions.
- Limits, logs and telemetry for ports, and a report of NIFs that hold a scheduler in dev and test.
- `mix bloodier.package` builds libraries for macOS and Linux that need no compiler to install.
- `Bloodier.Test` runs Blood tests in ExUnit.
- The code between Erlang and yours is written in Blood. C is left only in the launcher and the sandbox.
- A warning for NIFs that can call themselves without `max_steps:`.
