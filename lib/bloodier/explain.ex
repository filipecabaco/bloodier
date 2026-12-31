defmodule Bloodier.Explain do
  @moduledoc false
  # Says in Elixir's terms what a Blood type accepts, and finds the part of a value
  # that does not fit. Follows the same rules as the generated decoders.

  import Bitwise
  import Bloodier.Type, only: [short: 1]

  # Halfway to the next step, from where C rounds to infinity.
  @max_f32 3.4028235677973366e38

  def show(value), do: inspect(value, limit: 5, printable_limit: 60)

  @doc "`{path, expected, got}` for the first part that does not fit, or `nil`."
  def mismatch(type, value) do
    case check(type, value) do
      :ok -> nil
      {path, expected, got} -> {IO.iodata_to_binary(path), expected, got}
    end
  end

  def expected({:int, i} = t),
    do: "an integer from #{elem(range(t), 0)} to #{elem(range(t), 1)} (#{i})"

  def expected(t) when t in [:f32, :f64], do: "a float (#{t})"
  def expected(:bool), do: "true or false"
  def expected(:str), do: "a UTF-8 string"
  def expected({k, {:int, "u8"}}) when k in [:vec, :slice], do: "a binary"
  def expected({k, t}) when k in [:vec, :slice], do: "a list, each element #{expected(t)}"
  def expected({:option, t}), do: "nil, or #{expected(t)}"
  def expected({:tuple, ts}), do: "a tuple {#{Enum.map_join(ts, ", ", &shape/1)}}"
  def expected({:map, k, v}), do: "a map from #{shape(k)} to #{shape(v)}"
  def expected({:struct, _, fields}), do: "a map with #{fields(fields)}"
  def expected({:enum, _, variants}), do: "one of #{Enum.map_join(variants, ", ", &variant/1)}"

  def expected({:ref, name}),
    do: "a #{short(name)} reference, made by this module since it was last compiled"

  def expected({:handle, _, t}), do: expected(t)

  def expected({:fn, args, ret}) do
    n = length(args)
    returns = if ret == :unit, do: "", else: ", which returns #{expected(ret)}"
    "a function of #{n} argument#{if n != 1, do: "s"}#{returns}"
  end

  def expected(_), do: "another type"

  # A short form, for use inside other shapes.
  defp shape({:int, _}), do: "integer"
  defp shape(t) when t in [:f32, :f64], do: "float"
  defp shape(:bool), do: "boolean"
  defp shape(:str), do: "string"
  defp shape({k, {:int, "u8"}}) when k in [:vec, :slice], do: "binary"
  defp shape({k, t}) when k in [:vec, :slice], do: "[#{shape(t)}]"
  defp shape({:option, t}), do: "#{shape(t)} | nil"
  defp shape({:tuple, ts}), do: "{#{Enum.map_join(ts, ", ", &shape/1)}}"
  defp shape({:map, k, v}), do: "%{#{shape(k)} => #{shape(v)}}"
  defp shape({:struct, _, fields}), do: "%{#{fields(fields)}}"
  defp shape({:enum, _, variants}), do: Enum.map_join(variants, " | ", &variant/1)
  defp shape({:ref, name}), do: "#{short(name)} reference"
  defp shape({:handle, _, t}), do: shape(t)
  defp shape(_), do: "term"

  defp fields(fields), do: Enum.map_join(fields, ", ", fn {name, t} -> "#{name}: #{shape(t)}" end)

  defp variant({v, :unit}), do: inspect(tag(v))

  defp variant({v, {:tuple, ts}}),
    do: "{#{Enum.join([inspect(tag(v)) | Enum.map(ts, &shape/1)], ", ")}}"

  defp variant({v, {:struct, fs}}), do: "{#{inspect(tag(v))}, %{#{fields(fs)}}}"

  defp tag(v), do: v |> Macro.underscore() |> String.to_atom()

  defp range({:int, <<sign, bits::binary>>}) do
    bits = String.to_integer(bits)
    if sign == ?i, do: {-(1 <<< (bits - 1)), (1 <<< (bits - 1)) - 1}, else: {0, (1 <<< bits) - 1}
  end

  defp check({:int, _} = t, v) do
    {min, max} = range(t)
    if is_integer(v) and v >= min and v <= max, do: :ok, else: bad(t, v)
  end

  defp check(t, v) when t in [:f32, :f64] do
    cond do
      is_float(v) and t == :f32 and abs(v) >= @max_f32 ->
        {"", "a float that fits in 32 bits (f32)", show(v)}

      is_float(v) ->
        :ok

      is_integer(v) ->
        {"", expected(t), "the integer #{v}. Write #{v}.0, or convert it with `/ 1`"}

      true ->
        bad(t, v)
    end
  end

  defp check(:bool, v), do: if(is_boolean(v), do: :ok, else: bad(:bool, v))

  defp check(:str, v) do
    cond do
      not is_binary(v) ->
        bad(:str, v)

      String.valid?(v) ->
        :ok

      true ->
        {"", "a UTF-8 string",
         "#{show(v)}, which is not valid UTF-8. Take `[u8]` in Blood to accept any binary"}
    end
  end

  defp check({k, {:int, "u8"}} = t, v) when k in [:vec, :slice] do
    cond do
      is_binary(v) -> :ok
      is_list(v) -> {"", "a binary, since Blood bytes are Elixir binaries", show(v)}
      true -> bad(t, v)
    end
  end

  defp check({k, t} = type, v) when k in [:vec, :slice],
    do: if(is_list(v), do: elements(t, v, 0, v), else: bad(type, v))

  defp check({:option, _}, nil), do: :ok
  defp check({:option, t}, v), do: check(t, v)

  defp check({:tuple, ts} = t, v) do
    if is_tuple(v) and tuple_size(v) == length(ts),
      do:
        ts |> Enum.with_index() |> first(fn {t, i} -> within("{#{i}}", check(t, elem(v, i))) end),
      else: bad(t, v)
  end

  defp check({:map, k, t} = type, v) do
    if is_map(v) do
      first(v |> Map.to_list(), fn {key, value} ->
        with :ok <- within(" key", check(k, key)), do: within("[#{show(key)}]", check(t, value))
      end)
    else
      bad(type, v)
    end
  end

  defp check({:struct, _, fields} = type, v) do
    if is_map(v) do
      first(fields, fn {name, t} ->
        # Not every struct is enumerable, but each is a map.
        case v |> Map.to_list() |> Enum.find(fn {k, _} -> to_string_key(k) == name end) do
          {_, value} ->
            within(".#{name}", check(t, value))

          nil ->
            {"", expected(type), "#{show(v)}, which has no :#{name} key#{string_key(v, name)}"}
        end
      end)
    else
      bad(type, v)
    end
  end

  defp check({:enum, _, variants} = type, v) do
    found =
      Enum.find_value(variants, fn
        {name, :unit} ->
          if v == tag(name), do: :ok

        {name, payload} ->
          if is_tuple(v) and tuple_size(v) > 0 and elem(v, 0) == tag(name), do: payload
      end)

    case found do
      :ok ->
        :ok

      {:tuple, ts} when tuple_size(v) == length(ts) + 1 ->
        ts |> Enum.with_index(1) |> first(fn {t, i} -> within("{#{i}}", check(t, elem(v, i))) end)

      {:struct, fields} when tuple_size(v) == 2 ->
        within("{1}", check({:struct, "", fields}, elem(v, 1)))

      _ ->
        bad(type, v)
    end
  end

  defp check({:handle, _, t}, v), do: check(t, v)

  defp check({:fn, args, _} = t, v),
    do: if(is_function(v, length(args)), do: :ok, else: bad(t, v))

  # Only the NIF knows what a reference holds.
  defp check({:ref, _} = t, v), do: if(is_reference(v), do: :ok, else: bad(t, v))
  defp check(_, _), do: :ok

  defp elements(_, [], _, _), do: :ok

  defp elements(t, [h | rest], i, all) do
    with :ok <- within("[#{i}]", check(t, h)), do: elements(t, rest, i + 1, all)
  end

  defp elements(_, _, _, all), do: {"", "a proper list", "#{show(all)}, whose tail is not a list"}

  defp first(items, fun) do
    Enum.find_value(items, :ok, fn item -> with(:ok <- fun.(item), do: nil) end)
  end

  defp within(_, :ok), do: :ok
  defp within(path, {inner, expected, got}), do: {[path, inner], expected, got}
  defp bad(t, v), do: {"", expected(t), show(v)}

  defp to_string_key(k), do: if(is_atom(k), do: Atom.to_string(k))

  defp string_key(v, name),
    do: if(is_map_key(v, name), do: ", only the string #{inspect(name)}. Use atom keys", else: "")
end
