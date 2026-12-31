# BLOOD_CPU=generic mix run modes.exs
# What each way to run native code costs by itself, with Blood and with Rust.
alias Bench.Modes.{Nif, Port, Rust, RustPort}

crate = Path.join(__DIR__, "native/bench_port")
{_, 0} = System.cmd("cargo", ~w(build --release), cd: crate, stderr_to_stdout: true)

{:ok, _} =
  Supervisor.start_link([Port, {RustPort, Path.join(crate, "target/release/bench_port")}],
    strategy: :one_for_one
  )

# Median of 15 rounds, alternating the two so drift hits both alike.
compare = fn name, n, {blood, rust}, per ->
  if blood.() != rust.(), do: raise("#{name}: the two differ")
  time = fn f -> elem(:timer.tc(fn -> for(_ <- 1..n, do: f.()) end), 0) / n / per end
  rounds = for _ <- 1..15, do: {time.(blood), time.(rust)}
  median = fn i -> rounds |> Enum.map(&elem(&1, i)) |> Enum.sort() |> Enum.at(7) end
  {b, r} = {median.(0), median.(1)}

  IO.puts(
    "#{String.pad_trailing(name, 42)} blood #{Float.round(b, 3)} us   rust #{Float.round(r, 3)} us   blood/rust #{Float.round(b / r, 2)}"
  )

  {b, r}
end

megabyte = :binary.copy("a", 1_000_000)
ns = Enum.to_list(1..1_000_000)

many = fn m ->
  fn ->
    1..16
    |> Enum.map(fn _ -> Task.async(fn -> for(_ <- 1..2_000, do: m.xor("abc")) end) end)
    |> Task.await_many(:infinity)
  end
end

for {kind, blood, rust, n} <- [{"nif", Nif, Rust, 100_000}, {"port", Port, RustPort, 2_000}] do
  compare.(
    "#{kind}: add two integers",
    n,
    {fn -> blood.add(1, 2) end, fn -> rust.add(1, 2) end},
    1
  )

  compare.(
    "#{kind}: pass 1 MB",
    div(n, 100),
    {fn -> blood.size(megabyte) end, fn -> rust.size(megabyte) end},
    1
  )

  compare.(
    "#{kind}: take a function, unused",
    1_000,
    {fn -> blood.each(0, & &1) end, fn -> rust.each(0, & &1) end},
    1
  )

  compare.(
    "#{kind}: call a function once more",
    1,
    {fn -> blood.each(5_000, & &1) end, fn -> rust.each(5_000, & &1) end},
    5_000
  )
end

compare.(
  "any size of input: 3 bytes",
  10_000,
  {fn -> Nif.xor("abc") end, fn -> Rust.xor("abc") end},
  1
)

compare.("any size of input: 3 bytes, 16 processes", 1, {many.(Nif), many.(Rust)}, 2_000)

compare.(
  "any size of input: 1 MB",
  50,
  {fn -> Nif.xor(megabyte) end, fn -> Rust.xor(megabyte) end},
  1
)

{b1, r1} =
  compare.("one thread", 1, {fn -> Nif.one_thread(ns) end, fn -> Rust.one_thread(ns) end}, 1)

{b, r} =
  compare.("every core", 1, {fn -> Nif.many_threads(ns) end, fn -> Rust.many_threads(ns) end}, 1)

IO.puts(
  "every core against one, on #{System.schedulers_online()}: blood #{Float.round(b1 / b, 1)}, rust #{Float.round(r1 / r, 1)} times as fast"
)
