# To do

From the review by five personas (newcomer, operations, security, Rustler/Zigler veteran, package
author and coding agent). An item is ticked when it is fixed and has a test, or is documented.

## 1. Bugs

- [x] B1 A running port calls the wrong function after `recompile`
- [x] B2 A wrong value inside a struct crashes the error message
- [x] B3 `structs:` drops fields Blood does not know, and gives back a malformed struct
- [x] B4 Unknown options inside `nifs:` are ignored, `max_steps:` among them
- [x] B5 `precompiled:` with a wrong value crashes; a missing manifest is silent
- [x] B6 A lost library is not rebuilt, so a release can ship without native code
- [x] B7 Dev, test and prod delete each other's libraries
- [x] B8 A port pool stays smaller after a failed start
- [x] B9 32-bit ARM and RISC-V get the x86-64 library
- [x] B10 Unsupported machines are told to install a compiler that cannot help
- [x] B11 Enum variants with the same atom are accepted, and a map of them can hang the caller
- [x] B12 A wrong `otp_app:` fails at run time with an unrelated error
- [x] B13 Missing tools give raw errors (`cc`, Blood on musl, `BLOODIER_BLOOD` that is not there)
- [x] B14 A call cut off by shutdown says "not started"
- [x] B15 Variables set after start reach a restarted port
- [x] B16 `Bloodier.Program` ignores `allow:` with `crate:`
- [x] B17 Packaging after an edit drops the other targets without a word; `static --bundle` is accepted
- [x] B18 An f32 too large becomes infinity; `pub fn end` gives a raw syntax error
- [x] B19 Blood tests ran the code of an edit that had failed and was undone

## 2. Larger work

- [x] L1 The sandbox starts before any C code of the crate
- [x] L2 A timeout, a memory limit and shutdown kill a port from outside
- [x] L3 Linux: files not listed cannot be emptied or have their mode changed
- [x] L4 macOS: a port cannot read the environment of other processes
- [x] L5 `:net` opens only the files it needs
- [x] L6 Reads of one reference scale with the number of readers
- [x] L7 Waiting for a lock does not block a normal scheduler
- [x] L8 `max_steps:` with parallel loops
- [x] L9 Ports: a limit on the wait and on the queue, a finite default timeout, `max_calls:`
- [x] L10 Callbacks from a port are bounded; decoded replies are bounded
- [x] L11 Logs and telemetry
- [x] L12 Threads for callbacks are capped
- [x] L13 Binaries run on any CPU of their kind unless told otherwise, and the choice is in the cache key
- [x] L14 A Bloodier update does not outdate precompiled binaries
- [x] L15 A warning for an untested Blood version
- [x] L16 Specs with the real types
- [x] L17 Code that holds a scheduler too long is reported in dev and test

## 3. Onboarding, docs and publishing

- [x] D1 README setup: dependency, install command, Clang 16, `.gitignore`, version
- [x] D2 The `state:` example compiles
- [x] D3 Claims corrected: untrusted code, errors at once, readers never wait, `max_steps:`, programs
- [x] D4 `usage-rules.md`: a whole module, everyday syntax, `structs:`, lookups that work
- [x] D5 Better fixes for the wrong or circular compiler hints
- [x] D6 Guides: Docker and releases, debugging, publishing a package, what cannot be expressed
- [x] D7 Benchmarks: ordinary fast Rust, a row with many readers, overflow checks named
- [x] D8 Zigler in the comparison
- [x] D9 Changelog, CI, licence (MIT) and repository address
- [x] D10 Showcase brought up to date

## 4. Proposed, not agreed yet

From a comparison with [Bloodlet](https://github.com/mjrusso/bloodlet) and
[Bloodline](https://github.com/mjrusso/bloodline), which have these and Bloodier does not.

- [ ] P1 Events: a port's process sends messages to Elixir at any time, not only during a call
- [ ] P2 Casts, and several calls at once in one process of a port
- [ ] P3 A NIF asks the VM for a message when a file or socket is ready (`enif_select`)
- [ ] P4 A cleanup function of the user's own for values in `refs:`
