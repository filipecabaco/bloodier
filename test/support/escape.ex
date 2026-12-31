for {name, opts} <- [
      Jail: [allow: [:ffi]],
      Files: [allow: [:ffi, :fs]],
      Net: [allow: [:ffi, :net]],
      Env: [allow: [:ffi, :env]],
      Open: [allow: [:ffi], port: [sandbox: false]]
    ] do
  defmodule Module.concat(Bloodier.Escape, name) do
    use Bloodier,
        [otp_app: :bloodier, crate: "test/native/escape", port: true] |> Keyword.merge(opts)
  end
end
