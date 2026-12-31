defmodule Bloodier.CompileError do
  @moduledoc """
  Raised when Blood code, or the way a module uses it, does not compile.

  The message lists every problem at once: where it is in your `.ex` file, a stable
  code, the source line, and what to change. Tools can read `diagnostics` instead,
  a list of maps with `:file`, `:line`, `:column`, `:code`, `:message`, `:source`
  and `:fix`. All but `:code` and `:message` may be `nil`.

  `file` and `line` are those of the first problem, which is where Mix and editors
  put the error.
  """
  defexception [:file, :line, :column, diagnostics: []]

  @impl true
  def message(%{diagnostics: list}) do
    count = if length(list) > 1, do: "#{length(list)} problems\n\n", else: ""
    count <> Enum.map_join(list, "\n\n", &render/1)
  end

  defp render(d) do
    where = [d.file, d.line, d.column] |> Enum.reject(&is_nil/1) |> Enum.join(":")

    [
      "#{where}: #{d.message} [#{d.code}]",
      d.source && "    #{d.source}",
      d.source && d.column && "    #{String.duplicate(" ", d.column - 1)}^",
      d.fix && "  fix: #{d.fix}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join("\n")
  end
end
