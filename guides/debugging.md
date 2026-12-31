# Finding problems

## It does not compile

A `Bloodier.CompileError` has the line in your `.ex` file and usually a `fix:`. Blood checks syntax first, then
names, then types, so fixing one kind can show the next. What Bloodier generates is in
`_build/dev/bloodier/<module>`: `user/` is your code, and `glue/` connects it to the VM. You can run `blood`
in that folder yourself.

## It traps

`Bloodier.TrapError` has a `reason` and the line. To look closer, put the case in a Blood test and run

```sh
cd _build/dev/bloodier/my_app__native
blood test --trace 'native.the name of the test'
```

The name starts with `native.` in every module. It prints the last steps and the value of each variable.

## The VM disappears

Only a NIF can do that. The usual causes are recursion that goes too deep, and C code. Add `port: true` and
make the same call: the VM stays, and the `Bloodier.PortError` has the signal.

## It is slow

- In dev and test, a NIF that keeps a normal scheduler for over a millisecond, three times, is reported once
  with a fix. `config :bloodier, warn_slow_calls: false` turns that off.
- Measure in `MIX_ENV=prod`, since that report costs a little for each call.
- `blood profile` and `blood bench` measure Blood code by itself. `blood guide perf` explains them.
- If all time goes into passing data, keep the data in Blood with `refs:`, or take `[f64]`, `[u8]` or
  `[view str]`, which are not copied.

## Memory grows

- A trap in a NIF leaks what the call had allocated. `:erlang.memory/0` does not see it, because Blood has an
  allocator of its own: compare with the size the operating system reports. Use `fails` for what callers
  can cause.
- References are freed when Elixir's garbage collector finds them. A process that does little can hold many:
  `:erlang.garbage_collect(pid)` shows whether that is it.
- A port gives everything back when its process is replaced. `max_calls:` does that regularly.

## Compiling is slow

Nearly all time goes to the first build of a module. After an edit, on an M5 Pro, a module takes about 0.6 s:
0.27 s for Blood's compiler, 0.08 s for linking, and 0.2 s that macOS takes to check any new library before
it loads. macOS checks one library at a time, however many modules compile at once. It skips programs started from
a terminal that you list in System Settings, Privacy & Security, Developer Tools.
