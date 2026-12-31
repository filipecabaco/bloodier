defmodule Bloodier.Recursion do
  @moduledoc false
  # Finds NIFs that can reach a function which calls itself. Too many levels of that overflow the
  # stack, which no trap can catch, so it ends the VM. `max_steps:` stops most of them first, and
  # in a port only its process ends.
  #
  # It reads the text, and follows calls by plain name. Methods are left out, since the name alone
  # does not say whose they are.

  alias Bloodier.{Diagnostic, Stage}

  @doc "Warns about each of `functions` that has no `max_steps:`."
  def advise(%{port: nil} = config, functions) do
    calls = config.stage |> Path.join("user/**/*.blood") |> Path.wildcard() |> calls()

    for %{max_steps: nil, short: short} <- functions,
        name = Enum.find([short | reach(short, calls)], &(&1 in reach(&1, calls))) do
      %{file: file, line: line} = Diagnostic.new(config, :advice, "", at: short)

      what =
        if name == short,
          do: "#{short} can call itself",
          else: "#{short} uses #{name}, which can call itself"

      IO.warn(
        "#{what}, and a NIF that does so too many times overflows the stack and ends the VM. " <>
          "Add `nifs: [#{short}: [max_steps: 10_000]]` to `use Bloodier`, use a loop, or run it with `port: true`",
        file: file,
        line: line
      )
    end

    functions
  end

  def advise(_, functions), do: functions

  # Which functions each one names, from the text between its name and the next function or test.
  defp calls(files) do
    bodies =
      for file <- files,
          part <-
            file
            |> Stage.words()
            |> String.split(~r/^\s*(?:(?:pub |priv )?fn |(?=test "))/m)
            |> tl(),
          [_, name, body] <- [Regex.run(~r/\A(\w+)\b(?!\.)(.*)\z/s, part)],
          do: {name, body}

    known = MapSet.new(bodies, &elem(&1, 0))

    Map.new(bodies, fn {name, body} ->
      named = Regex.scan(~r/(?<![.\w])(\w+)(?:<[^()]*>)?\(/, body, capture: :all_but_first)
      {name, named |> List.flatten() |> Enum.uniq() |> Enum.filter(&(&1 in known))}
    end)
  end

  # All that a call of `name` can lead to, nearest first. It has `name` itself only if there is a
  # way back.
  defp reach(name, calls), do: reach(Map.get(calls, name, []), calls, [])
  defp reach([], _, seen), do: Enum.reverse(seen)

  defp reach([name | rest], calls, seen) do
    if name in seen,
      do: reach(rest, calls, seen),
      else: reach(rest ++ Map.get(calls, name, []), calls, [name | seen])
  end
end
