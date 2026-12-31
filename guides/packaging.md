# Publishing a package that uses Bloodier

People who install your package should not need Blood. Ship libraries that are already built.

1. In the module, say where they come from:

   ```elixir
   use Bloodier, otp_app: :my_package, precompiled: :bundled
   ```

2. Build them, on a Mac if macOS should be covered. Linux targets need `zig`:

   ```sh
   mix bloodier.package MyPackage.Native --targets all --bundle
   ```

3. Add the folder to the files of your package, in `mix.exs`:

   ```elixir
   package: [files: ~w(lib mix.exs README.md priv/bloodier)]
   ```

   Leave out `priv/native`, which holds what your own machine built.

4. Run `mix hex.build --unpack` and look for `priv/bloodier/*.manifest` and a folder of libraries.

Repeat step 2 after every change to the Blood code. The manifest has a hash of it, and if they differ, users
get a warning and a build from source. The task names the targets that are out of date.

## Downloads instead

A Hex package can be 16 MB packed and 128 MB unpacked at most. For many modules or targets, use
`precompiled: [base_url: "https://github.com/me/my_package/releases/download/v1.0.0"]`, leave out `--bundle`,
upload what is in `artifacts/`, and only then publish. The manifest still belongs in `:files`: it has the
checksum of each file, and a download that does not match stops the build.

## Good to know

- `BLOODIER_BUILD=1` builds from source, for users who do not want your binaries, and for your own tests.
- An update of Bloodier does not outdate your libraries, unless its changelog says so.
- Programs (`Bloodier.Program`) cannot be precompiled.
- The `static` format is for people who build their own Erlang VM.
