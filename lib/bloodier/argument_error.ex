defmodule Bloodier.ArgumentError do
  @moduledoc """
  Raised when an argument does not fit the type its Blood function declares.

  The message says which part of the argument is wrong, what was expected and what
  was found. It is worked out only when read, so valid calls pay nothing for it.
  `index` counts arguments from 1, and `value` is the whole argument.

  When `returned` is true, the argument is a function, and `value` is what it returned.
  """
  defexception [:module, :function, :arity, :index, :value, returned: false]

  alias Bloodier.Explain

  @impl true
  def message(%{module: module, function: name, arity: arity, index: index, value: value} = e) do
    call = "#{inspect(module)}.#{name}/#{arity}: argument #{index}"

    case param(module, name, arity, index) do
      nil ->
        "#{call} has the wrong type, got: #{Explain.show(value)}"

      # The type is right, so it is stale, of another type, or passed twice.
      {%{name: param, type: {:ref, _} = type}, [_ | _]} when is_reference(value) ->
        "#{call} (#{param}) is not valid\n  expected: #{Explain.expected(type)}, and not one passed earlier in this call\n  got: #{Explain.show(value)}"

      {%{name: param, type: {:fn, _, type}}, _} when e.returned ->
        "#{call} (#{param}) returned a value that is not valid" <>
          explain("the result", type, value)

      {%{name: param, type: type}, _} ->
        "#{call} (#{param}) is not valid" <> explain(param, type, value)
    end
  end

  defp explain(what, type, value) do
    {path, expected, got} =
      Explain.mismatch(type, value) || {"", Explain.expected(type), Explain.show(value)}

    at = if path == "", do: "", else: "\n  at: #{what}#{path}"
    "#{at}\n  expected: #{expected}\n  got: #{got}"
  end

  defp param(module, name, arity, index) do
    with true <- function_exported?(module, :__bloodier__, 0),
         %{params: params} <-
           Enum.find(
             module.__bloodier__().functions,
             &(&1.name == Atom.to_string(name) and length(&1.args) == arity)
           ) do
      param = Enum.at(params, index - 1)
      {param, params |> Enum.take(index - 1) |> Enum.filter(&(&1.type == param.type))}
    else
      _ -> nil
    end
  end
end
