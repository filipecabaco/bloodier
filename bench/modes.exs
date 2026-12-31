# BLOOD_CPU=generic mix run modes.exs
alias Bench.Modes.{Nif, Port}
{:ok, _} = Supervisor.start_link([Port], strategy: :one_for_one)

median = fn n, f ->
  times = for _ <- 1..15, do: elem(:timer.tc(fn -> for(_ <- 1..n, do: f.()) end), 0) / n
  times |> Enum.sort() |> Enum.at(7)
end

say = fn label, us -> IO.puts("#{String.pad_trailing(label, 34)} #{Float.round(us, 2)} us") end

megabyte = :binary.copy("a", 1_000_000)
ns = Enum.to_list(1..1_000_000)

for {name, m} <- [nif: Nif, port: Port] do
  say.("#{name}: add two integers", median.(2_000, fn -> m.add(1, 2) end))
  say.("#{name}: pass 1 MB", median.(20, fn -> m.size(megabyte) end))
  say.("#{name}: take a function, unused", median.(1_000, fn -> m.each(0, & &1) end))
  say.("#{name}: call a function once more", median.(1, fn -> m.each(10_000, & &1) end) / 10_000)
end

one = median.(1, fn -> Nif.one_thread(ns) end)
many = median.(1, fn -> Nif.many_threads(ns) end)

IO.puts(
  "threads: #{Float.round(one / many, 1)} times as fast on #{System.schedulers_online()} cores"
)
