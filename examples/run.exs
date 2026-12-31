# mix run examples/run.exs
for f <- ~w(stats refs callbacks port state program), do: Code.compile_file("examples/#{f}.ex")
alias MyApp.{Dictionary, Index, Parser, Rows, Shout, Sort, Stats}

show = fn label, fun ->
  out =
    try do
      inspect(fun.())
    rescue
      e -> "** (#{inspect(e.__struct__)}) #{Exception.message(e)}"
    end

  IO.puts("#{label}\n  #{out}")
end

show.("Stats.summary([1.0, 5.0])", fn -> Stats.summary([1.0, 5.0]) end)
show.("Stats.summary([])", fn -> Stats.summary([]) end)
show.("Stats.summary([1.0, :two])", fn -> Stats.summary([1.0, :two]) end)
show.("Stats.at([1.0, 5.0], 9)", fn -> Stats.at([1.0, 5.0], 9) end)
show.("Stats.collatz(27)", fn -> Stats.collatz(27) end)
show.("Stats.collatz(0)", fn -> Stats.collatz(0) end)

{:ok, tests} = Bloodier.Test.run(Stats)
IO.puts("blood tests: #{inspect(tests)}")

# References inside lists.
docs = Index.build(["to be or not to be", "let it be"])
show.("docs = Index.build([..])", fn -> docs end)
show.("Index.total(docs, \"be\")", fn -> Index.total(docs, "be") end)

# Blood calls Elixir, in the process that made the call.
show.("Rows.each_row(\"a,b\\nc\", &IO.inspect/2)", fn ->
  Rows.each_row("a,b\nc", fn n, row -> IO.inspect({self(), n, row}) && true end)
end)

show.("Rows.each_row(.., stop at row 1)", fn -> Rows.each_row("a\nb\nc", fn _, _ -> false end) end)
show.("Rows.each_row(.., return :yes)", fn -> Rows.each_row("a,b", fn _, _ -> :yes end) end)
show.("Rows.each_row(.., raise)", fn -> Rows.each_row("a,b", fn _, _ -> raise "stop here" end) end)

# The same kind of code, in processes of its own.
show.("Parser.sum([1, 2, 3]) before it is started", fn -> Parser.sum([1, 2, 3]) end)
{:ok, _} = Supervisor.start_link([Parser], strategy: :one_for_one)
show.("Parser.sum([1, 2, 3])", fn -> Parser.sum([1, 2, 3]) end)
show.("Parser.collatz(0)", fn -> Parser.collatz(0) end)
show.("Parser.depth([0], 0)", fn -> Parser.depth([0], 0) end)
show.("Parser.sum([1, 2, 3])", fn -> Parser.sum([1, 2, 3]) end)

# A process that keeps a value, made when it starts.
path = Path.join(System.tmp_dir!(), "bloodier_words.txt")
File.write!(path, Enum.map_join(1..200_000, "\n", &"word#{&1}"))
{:ok, _} = Supervisor.start_link([{Dictionary, start: [path], files: [read: path]}], strategy: :one_for_one)

for _ <- 1..2 do
  {us, line} = :timer.tc(fn -> Dictionary.line("word777") end)
  IO.puts("Dictionary.line(\"word777\")\n  #{line}, after #{us} µs")
end

show.("Dictionary.between(\"word5\", \"word1\")", fn -> Dictionary.between("word5", "word1") end)
show.("Dictionary.between(\"word5\", \"word10\")", fn -> Dictionary.between("word5", "word10") end)
File.rm!(path)

# Whole programs.
show.("Shout.run([], input: \"hello\\n\")", fn -> Shout.run([], input: "hello\n") end)
show.("Sort.run([\"-n\"], input: ..)", fn -> Sort.run(["-n"], input: ["10\n", "9\n"]) end)

show.("Shout.stream(..) |> Enum.take(1)", fn ->
  endless = Stream.repeatedly(fn -> "abc\n" end)
  [] |> Shout.stream(input: endless) |> Enum.take(1) |> hd() |> binary_part(0, 8)
end)

try do
  Code.compile_string(
    ~S'''
    defmodule MyApp.Sneaky do
      use Bloodier, otp_app: :bloodier

      ~B"""
      pub fn slurp(path: str) -> str needs { std.sys.Fs } {
          std.sys.Fs.read_text(path) ?? ""
      }
      """
    end
    ''',
    "lib/my_app/sneaky.ex"
  )
rescue
  e -> IO.puts("sneaky\n  ** (#{inspect(e.__struct__)}) #{Exception.message(e)}")
end
