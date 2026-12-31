defmodule Bloodier.TrapError do
  @moduledoc """
  Raised when Blood code traps: overflow, bad index, exhausted step budget.

  Match on `reason`. The message adds the line in your source and what to change.

  The VM survives, but Blood skips destructors on a trap, so memory owned by the
  failed call can leak. Treat a trap as a bug, not as control flow.
  """
  defexception [:module, :function, :arity, :reason, :code, :detail]

  # Blood's own list. With `port:`, only reasons the VM already knows can arrive.
  @reasons ~w(integer_overflow division_by_zero shift_out_of_bounds bounds_check requires_violation
              ensures_violation arena_out_of_memory step_budget_exceeded assertion_failed utf8_boundary
              heap_budget_exceeded callback_off_thread host_memory_limit host_depth_limit
              buffer_copy_budget_exceeded host_step_limit empty_read use_after_free double_free
              change_under_view deadlock trap)a
  @doc false
  def reasons, do: @reasons

  @impl true
  def message(e) do
    {where, what} = parse(e.detail)

    [
      "#{inspect(e.module)}.#{e.function}/#{e.arity} trapped: #{e.reason}#{what && ", " <> what}",
      where && "  at: #{where}",
      fix(e) && "  fix: #{fix(e)}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join("\n")
  end

  # "trap: REASON in PACKAGE:FUNCTION at PATH:LINE: WHAT", where the last parts may be missing.
  defp parse(detail) do
    case Regex.run(~r/^.*?trap: \S+(?: in (\S+))?(?: at (\S+:\d+))?(?:: (.*))?$/s, detail) do
      [_ | parts] ->
        [function, place, what] =
          parts |> Enum.map(&blank/1) |> Enum.concat([nil, nil]) |> Enum.take(3)

        name = function && function |> String.split([":", "."]) |> List.last()
        # Generated code has no line of the user's.
        glue? = function != nil and String.starts_with?(function, "bloodier")
        {if(place && not glue?, do: "#{place} (in #{name})"), what}

      _ ->
        {nil, blank(detail)}
    end
  end

  defp blank(text), do: if(text in [nil, ""], do: nil, else: String.trim(text))

  defp fix(%{detail: detail, reason: :requires_violation}) when is_binary(detail) do
    if detail =~ "mutex_trap_unrecoverable",
      do:
        "an earlier call trapped while it could change this value, so Blood no longer lets anyone use it. Fix that trap, and make a new reference"
  end

  defp fix(%{detail: "trap: assertion_failed in bloodier" <> _}),
    do:
      "a `bloodier.Ref` was kept after the call that received it, and Elixir has let go of the value since. Use it only during that call"

  defp fix(%{reason: :bounds_check}),
    do: "check the index first: `if i < xs.len() { xs[i] } else { .. }`"

  defp fix(%{reason: :integer_overflow}),
    do:
      "use a wider type, `a.checked_add(b) ?? fallback`, or `a.wrapping_add(b)` if wrapping is intended"

  defp fix(%{reason: :step_budget_exceeded} = e),
    do:
      "look for a loop that does not end. If the work is that large, raise `nifs: [#{e.function}: [max_steps: ..]]` in `use Bloodier`"

  defp fix(%{reason: r}) when r in [:divide_by_zero, :division_by_zero, :div_by_zero],
    do: "check the divisor, or declare `fails { .. }` to return `{:error, reason}`"

  defp fix(_), do: nil
end
