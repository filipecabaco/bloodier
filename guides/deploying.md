# Deploying

A release holds the compiled code. The machine that runs it needs neither Blood nor a C compiler.

## What the build needs

- Blood, and a C compiler that `cc` or `CC` names.
- On Linux, `clang` 16 or newer and `lld`, which Blood itself uses.
- Linux with glibc. On Alpine, Blood runs with `gcompat`:
  `apk add gcc musl-dev clang lld gcompat linux-headers`.

## Docker

```dockerfile
FROM elixir:1.20-otp-29 AS build
RUN apt-get update && apt-get install -y clang lld
RUN curl -fsSL https://blood-lang.org/install.sh | sh
ENV PATH="/root/.blood/bin:$PATH" MIX_ENV=prod
RUN blood toolchain install 0.0.28
WORKDIR /app
COPY . .
RUN mix local.hex --force && mix deps.get --only prod && mix release

FROM elixir:1.20-otp-29-slim
COPY --from=build /app/_build/prod/rel/my_app /app
CMD ["/app/bin/my_app", "start"]
```

Use the same distribution, or a newer one, for the second image. A library built with glibc does not load on
Alpine, and one built with a newer glibc does not load on an older one.

Put `_build` and `priv/native` in `.dockerignore`, so that nothing built on your machine gets into the image.
To speed up later builds, keep `/root/.cache/blood` in a cache mount.

## Which processors it runs on

Every processor of its kind: `aarch64`, or `x86-64`. To use all that your servers have, name their type in
`BLOOD_CPU` or `config :bloodier, cpu: "..."`, with a name Clang knows. A server that lacks an instruction
then stops the VM (signal 4). `native` means the machine that builds.

macOS needs version 15 on Apple silicon.

## Nerves

Bloodier reads `TARGET_ARCH`, `TARGET_OS` and `TARGET_ABI`, which Nerves sets, and picks the matching
precompiled library. That covers 64-bit ARM and x86-64. Blood has no 32-bit ARM or RISC-V, and compiling
there is refused with a message.

## Ports in production

- The sandbox needs Linux 5.13 or newer with Landlock, or macOS. Where it cannot be set up, the process does
  not start, and `Bloodier.PortError` says why. Docker's default settings allow it.
- Set `size:` to how many calls should run at once, and `timeout:` to the longest that one may take.
- Watch `Bloodier.Port.status/1` and the events in `Bloodier.Telemetry`.
