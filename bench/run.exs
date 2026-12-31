# BLOOD_CPU=generic mix run run.exs   (Rust also targets the generic CPU by default)
alias Bench.{RegexBlood, WithBlood, WithRust}

floats = for i <- 1..100_000, do: i * 1.0
bin = :crypto.strong_rand_bytes(1_000_000)
points = for i <- 1..10_000, do: %{x: i * 1.0, y: 2.0}
text = Enum.map_join(1..20_000, " ", &"word#{&1}")
words = String.split(text)
ascii = String.duplicate("The quick brown fox. ", 48_000)
repeated = for i <- 1..20_000, do: "word#{rem(i, 1000)}"

:rand.seed(:exsss, {1, 2, 3})
pick = &Enum.random/1

log =
  for _ <- 1..60_000, into: "" do
    "2026-12-30T10:#{pick.(10..59)}:#{pick.(10..59)} #{pick.(~w(INFO INFO INFO WARN ERROR))} " <>
      "user#{pick.(1..9999)}@#{pick.(~w(example acme))}.com GET /api/#{pick.(~w(items users))}/#{pick.(1..99_999)} #{pick.([200, 200, 404, 500])} #{pick.(1..900)}ms\n"
  end

same = fn n, f -> {n, f} end

regex = fn p ->
  fn
    WithBlood -> RegexBlood.count(p, log)
    m -> m.count(p, log)
  end
end

# Values kept in native code between calls. Each side makes its own.
line = log |> String.split("\n") |> hd()

kept =
  for {m, impl} <- [{WithBlood, RegexBlood}, {WithRust, WithRust}], into: %{} do
    {:ok, re} = impl.compile("user[0-9]+@acme\\.com")
    {m, %{impl: impl, re: re, table: impl.table(words), counter: impl.counter()}}
  end

keep = fn f -> fn m -> f.(kept[m].impl, kept[m]) end end

cases = [
  {"add two integers", same.(200_000, & &1.add(1, 2))},
  {"sum a list of 100k floats", same.(80, & &1.sum(floats))},
  {"xor a 1 MB binary", same.(200, & &1.xor(bin))},
  {"scale 10k maps", same.(60, & &1.scale(points, 2.0))},
  {"split into 20k strings", same.(30, & &1.words(text))},
  {"upcase a 1 MB binary", same.(20, & &1.upcase(ascii))},
  {"join 20k strings", same.(20, & &1.join(words))},
  {"count 20k words", same.(10, & &1.frequencies(repeated))},
  {"collatz to 100k", same.(4, & &1.collatz(100_000))},
  {"regex literal: ERROR", same.(20, regex.("ERROR"))},
  {"regex choice: ERROR|WARN", same.(10, regex.("ERROR|WARN"))},
  {"regex email", same.(4, regex.("[a-z0-9]+@[a-z]+\\.com"))},
  {"regex slow requests", same.(4, regex.("[5-9][0-9][0-9]ms"))},
  {"kept regex, one line", same.(100_000, keep.(& &1.matches(&2.re, line)))},
  {"kept table, look up a word", same.(100_000, keep.(& &1.lookup(&2.table, "word777")))},
  {"kept counter, add one", same.(100_000, keep.(& &1.bump(&2.counter, 1)))},
  {"compile regex, one line",
   same.(2_000, keep.(fn i, _ -> i.count("user[0-9]+@acme\\.com", line) end))}
]

IO.puts("log: #{div(byte_size(log), 1000)} KB")

report = fn name, b, r ->
  IO.puts(
    "#{String.pad_trailing(name, 28)} blood #{Float.round(b, 3)} us   rust #{Float.round(r, 3)} us   blood/rust #{Float.round(b / r, 2)}"
  )
end

# Median of 15 rounds, alternating the two so drift hits both alike.
only = System.argv()

measured =
  for {name, {n, f}} <- cases, only == [] or Enum.any?(only, &String.contains?(name, &1)) do
    {b, r} = {f.(WithBlood), f.(WithRust)}
    if b != r, do: raise("#{name}: #{inspect(b, limit: 5)} is not #{inspect(r, limit: 5)}")

    # A fresh process per measurement, so garbage from one cannot slow the next.
    time = fn m ->
      Task.async(fn -> elem(:timer.tc(fn -> for(_ <- 1..n, do: f.(m)) end), 0) / n end)
      |> Task.await(:infinity)
    end

    rounds = for _ <- 1..15, do: {time.(WithBlood), time.(WithRust)}
    median = fn i -> rounds |> Enum.map(&elem(&1, i)) |> Enum.sort() |> Enum.at(7) end
    {b, r} = {median.(0), median.(1)}

    report.(name, b, r)
    {b, r}
  end

if only == [] do
  ratios = for {b, r} <- measured, do: b / r
  mean = :math.exp(Enum.sum_by(ratios, &:math.log/1) / length(ratios))
  IO.puts("geometric mean of the ratios: #{Float.round(mean, 3)}")
  {b, r} = Enum.unzip(measured)
  report.("one call of each", Enum.sum(b), Enum.sum(r))
end

# One value read by many processes at once, which shows what its reference count costs.
for readers <- [1, 4, System.schedulers_online()],
    name = "kept table, #{readers} readers",
    only == [] or Enum.any?(only, &String.contains?(name, &1)) do
  time = fn m ->
    %{impl: impl, table: table} = kept[m]
    n = 200_000
    read = fn -> for(_ <- 1..n, do: impl.lookup(table, "word777")) end

    {us, _} =
      :timer.tc(fn ->
        1..readers |> Enum.map(fn _ -> Task.async(read) end) |> Task.await_many(:infinity)
      end)

    us / (n * readers)
  end

  rounds = for _ <- 1..7, do: {time.(WithBlood), time.(WithRust)}
  median = fn i -> rounds |> Enum.map(&elem(&1, i)) |> Enum.sort() |> Enum.at(3) end
  report.(name, median.(0), median.(1))
end
