defmodule Bloodier.Type do
  @moduledoc false
  # Parses the signatures and declarations printed by `blood map` and `blood show`.

  @ints ~w(i8 i16 i32 i64 u8 u16 u32 u64)

  defguard is_numeric(t) when t in [:f32, :f64] or (is_tuple(t) and elem(t, 0) == :int)
  # Small enough for a register, so it crosses to and from C as it is.
  defguard is_scalar(t) when t == :bool or is_numeric(t)
  defguard is_list_kind(k) when k in [:vec, :slice]

  @doc "The last part of a full name."
  def short(name), do: name |> String.split(".") |> List.last()

  @doc "Parses `pub fn ns.name(a: T) -> R needs { S } fails { E }`."
  def parse_fn(sig) do
    with [:pub, :fn, {:id, name} | rest] <- tokens(sig),
         ["(" | rest] <- rest,
         {params, rest} <- params(rest, []) do
      {ret, rest} =
        case rest do
          ["->" | rest] -> type(rest)
          rest -> {:unit, rest}
        end

      {:ok,
       %{
         name: name,
         params: params,
         ret: ret,
         needs: row(rest, "needs"),
         fails: row(rest, "fails")
       }}
    else
      _ -> {:error, "unsupported signature `#{sig}`"}
    end
  catch
    {:unsupported, what} -> {:error, "unsupported type near `#{what}` in `#{sig}`"}
  end

  @doc "Parses the text of a struct or enum declaration."
  def parse_decl(text) do
    case text |> tokens() |> drop_to_decl() do
      [{:id, "struct"}, {:id, _}, "{" | rest] -> {:struct, rest |> fields([]) |> elem(0)}
      [{:id, "enum"}, {:id, _}, "{" | rest] -> {:enum, variants(rest, [])}
      _ -> throw({:unsupported, text})
    end
  end

  @doc "Renders a type as Blood source, with slices as the `Vec` that owns them."
  def render(t) when t in [:f32, :f64, :bool, :str], do: Atom.to_string(t)
  def render(:view_str), do: "view str"
  def render(:unit), do: "()"
  def render({:int, i}), do: i
  def render({k, t}) when is_list_kind(k), do: "Vec<#{render(t)}>"
  def render({:option, t}), do: "Option<#{render(t)}>"
  def render({:result, t, e}), do: "Result<#{render(t)}, #{render(e)}>"
  def render({:map, k, v}), do: "Map<#{render(k)}, #{render(v)}>"
  def render({:tuple, ts}), do: "(#{Enum.map_join(ts, ", ", &render/1)})"
  def render({:named, n}), do: n
  def render({:ref, n}), do: n

  def render({:fn, args, ret}),
    do:
      "|#{Enum.map_join(args, ", ", fn {mode, t} -> mode(mode) <> param(t) end)}| -> #{render(ret)}"

  def render({:handle, kind, t}), do: "bloodier.#{kind}<#{render(t)}>"

  @doc "Renders the type of a parameter, where a slice is only borrowed."
  def param({:slice, t}), do: "[#{render(t)}]"
  def param(t), do: render(t)

  @doc "The word before a parameter that says how it is passed."
  def mode(:view), do: ""
  def mode(mode), do: "#{mode} "

  @doc "Whether Elixir gets this parameter back, edited. A `mut` reference changes in place instead."
  def edited?(%{mode: :mut, type: {:ref, _}}), do: false
  def edited?(p), do: p.mode == :mut

  @doc "Whether a value of this type can be told to be large at once: a binary, a list or a map."
  def sized?(t), do: t == :str or (is_tuple(t) and elem(t, 0) in [:vec, :slice, :map])

  @doc "The first answer other than `nil` that `fun` gives for `type` or a type inside it."
  def find(type, decls, fun), do: type |> all(decls) |> Enum.find_value(fun)

  @doc "`type`, and every type inside it."
  def all(type, decls), do: [type | type |> inner(decls) |> Enum.flat_map(&all(&1, decls))]

  defp inner({:named, name}, decls) do
    case Map.fetch!(decls, name) do
      {:struct, fields} ->
        for {_, t} <- fields, do: t

      {:enum, variants} ->
        Enum.flat_map(variants, fn
          {_, :unit} -> []
          {_, {:tuple, ts}} -> ts
          {_, {:struct, fields}} -> for {_, t} <- fields, do: t
        end)
    end
  end

  defp inner({:tuple, ts}, _), do: ts
  defp inner({k, t}, _) when k in [:vec, :slice, :option], do: [t]
  defp inner({k, a, b}, _) when k in [:map, :result], do: [a, b]
  defp inner({:fn, args, ret}, _), do: [ret | for({_, t} <- args, do: t)]
  defp inner(_, _), do: []

  @doc "The Elixir typespec for a type, as source."
  def spec({:int, "u" <> _}), do: "non_neg_integer()"
  def spec({:int, _}), do: "integer()"
  def spec(t) when t in [:f32, :f64], do: "float()"
  def spec(:bool), do: "boolean()"
  def spec(t) when t in [:str, :view_str], do: "String.t()"
  def spec(:unit), do: ":ok"
  def spec({k, {:int, "u8"}}) when is_list_kind(k), do: "binary()"
  def spec({k, t}) when is_list_kind(k), do: "[#{spec(t)}]"
  def spec({:option, t}), do: "#{spec(t)} | nil"
  def spec({:result, t, e}), do: "{:ok, #{spec(t)}} | {:error, #{spec(e)}}"
  def spec({:map, k, v}), do: "%{optional(#{spec(k)}) => #{spec(v)}}"
  def spec({:tuple, ts}), do: "{#{Enum.map_join(ts, ", ", &spec/1)}}"
  def spec({:named, name}), do: "#{type_name(name)}()"
  def spec({:ref, _}), do: "reference()"

  def spec({:fn, args, ret}),
    do:
      "(#{Enum.map_join(args, ", ", fn {_, t} -> spec(t) end)} -> #{if ret == :unit, do: "any()", else: spec(ret)})"

  def spec({:handle, _, _}), do: "reference()"

  # Every type of Elixir, which a module cannot define again.
  @taken ~w(any arity as_boolean atom binary bitstring boolean byte char charlist cons float
            fun function identifier improper_list integer iodata iolist keyword list map
            maybe_improper_list mfa module neg_integer nil no_return node none
            nonempty_binary nonempty_bitstring nonempty_charlist nonempty_improper_list
            nonempty_list nonempty_maybe_improper_list nonempty_string non_neg_integer number
            pid port pos_integer record reference string struct term timeout tuple)

  @doc "What a Blood type is called in Elixir: `native.geo.Point` is `geo_point`."
  def type_name(full) do
    [_ | path] = String.split(full, ".")
    name = Enum.map_join(path, "_", &Macro.underscore/1)
    if name in @taken, do: name <> "_t", else: name
  end

  @doc "The Elixir types, as source, for the named types in `types`."
  def typedefs(types, decls, structs) do
    types
    |> Enum.flat_map(&all(&1, decls))
    |> Enum.flat_map(&with({:named, name} <- &1, do: [name], else: (_ -> [])))
    |> Enum.uniq()
    # Two packages can have a type of the same name, which then stands for either.
    |> Enum.group_by(&type_name/1, &definition(decls[&1], structs[&1]))
    |> Enum.map(fn {name, bodies} ->
      "#{name} :: #{bodies |> Enum.uniq() |> Enum.join(" | ")}"
    end)
  end

  defp definition({:struct, fields}, module) do
    struct =
      if module, do: [":__struct__ => #{module |> String.to_atom() |> inspect()}"], else: []

    "%{#{Enum.join(struct ++ map_fields(fields), ", ")}}"
  end

  defp definition({:enum, []}, _), do: "none()"
  defp definition({:enum, variants}, _), do: Enum.map_join(variants, " | ", &variant/1)

  defp map_fields(fields), do: for({name, t} <- fields, do: ":#{name} => #{spec(t)}")

  defp variant({name, :unit}), do: ":#{Macro.underscore(name)}"

  defp variant({name, {:struct, fields}}),
    do: "{:#{Macro.underscore(name)}, %{#{Enum.join(map_fields(fields), ", ")}}}"

  defp variant({name, {:tuple, ts}}),
    do: "{#{Enum.join([":#{Macro.underscore(name)}" | Enum.map(ts, &spec/1)], ", ")}}"

  @doc "The Elixir type of one way to fail."
  def error_spec({:named, name} = t, decls) do
    case Map.fetch!(decls, name) do
      {:enum, _} -> spec(t)
      {:struct, []} -> variant({short(name), :unit})
      {:struct, fields} -> variant({short(name), {:struct, fields}})
    end
  end

  # -- tokens ---------------------------------------------------------------

  defp tokens(text) do
    text = Regex.replace(~r{//[^\n]*}, text, "")

    ~r/->|[A-Za-z_][A-Za-z0-9_.#]*|\d+|"[^"]*"|\S/
    |> Regex.scan(text)
    |> Enum.map(fn
      ["pub"] -> :pub
      ["fn"] -> :fn
      [<<c, _::binary>> = id] when c in ?a..?z or c in ?A..?Z or c == ?_ -> {:id, id}
      [punct] -> punct
    end)
  end

  defp drop_to_decl([{:id, k} | _] = ts) when k in ["struct", "enum"], do: ts
  defp drop_to_decl([_ | ts]), do: drop_to_decl(ts)
  defp drop_to_decl([]), do: []

  defp params([")" | rest], acc), do: {Enum.reverse(acc), rest}
  defp params(["," | rest], acc), do: params(rest, acc)

  defp params([{:id, "mut"} | rest], acc), do: param(rest, :mut, acc)
  defp params([{:id, "move"} | rest], acc), do: param(rest, :move, acc)
  defp params(rest, acc), do: param(rest, :view, acc)

  # Strings that are only read. A parameter is the one place where something owns them.
  defp param([{:id, name}, ":", "[", {:id, "view"}, {:id, "str"}, "]" | rest], :view, acc),
    do: params(rest, [%{name: name, mode: :view, type: {:slice, :view_str}} | acc])

  defp param([{:id, name}, ":" | rest], mode, acc) do
    {t, rest} = rest |> type() |> closure()
    params(rest, [%{name: name, mode: mode, type: t} | acc])
  end

  defp param(other, _, _), do: throw({:unsupported, inspect(Enum.take(other, 3))})

  # `f: |A, B| -> C`, also written `(A, B) -> C` and `A -> C`.
  defp closure({t, ["->" | rest]}) do
    args =
      case t do
        {:closure, args} -> args
        :unit -> []
        {:tuple, ts} -> Enum.map(ts, &{:view, &1})
        t -> [{:view, t}]
      end

    {ret, rest} = type(rest)
    {{:fn, args, ret}, rest}
  end

  defp closure({{:closure, _}, _}), do: throw({:unsupported, "|..|"})
  defp closure(plain), do: plain

  defp closure_args(["|" | rest], acc), do: {{:closure, Enum.reverse(acc)}, rest}
  defp closure_args(["," | rest], acc), do: closure_args(rest, acc)
  defp closure_args([{:id, "mut"} | _], _), do: throw({:unsupported, "|mut ..|"})

  defp closure_args([{:id, "move"} | rest], acc) do
    {t, rest} = type(rest)
    closure_args(rest, [{:move, t} | acc])
  end

  defp closure_args(rest, acc) do
    {t, rest} = type(rest)
    closure_args(rest, [{:view, t} | acc])
  end

  defp type([{:id, i} | rest]) when i in @ints, do: {{:int, i}, rest}
  defp type([{:id, "f32"} | rest]), do: {:f32, rest}
  defp type([{:id, "f64"} | rest]), do: {:f64, rest}
  defp type([{:id, "bool"} | rest]), do: {:bool, rest}
  defp type([{:id, "str"} | rest]), do: {:str, rest}

  defp type([{:id, "bloodier." <> kind}, "<" | rest]) when kind in ["Ref", "RefMut"] do
    {[t], rest} = types(rest, ">", [])
    {{:handle, kind, t}, rest}
  end

  defp type([{:id, name}, "<" | rest]) do
    {args, rest} = types(rest, ">", [])

    case {short(name), args} do
      {"Vec", [t]} -> {{:vec, t}, rest}
      {"Option", [t]} -> {{:option, t}, rest}
      {"Result", [t, e]} -> {{:result, t, e}, rest}
      {"Map", [k, v]} -> {{:map, k, v}, rest}
      _ -> throw({:unsupported, name <> "<..>"})
    end
  end

  defp type([{:id, "view"} | _]), do: throw({:unsupported, "view"})
  defp type([{:id, name} | rest]), do: {{:named, name}, rest}

  defp type(["[" | rest]) do
    {t, rest} = type(rest)

    case rest do
      ["]" | rest] -> {{:slice, t}, rest}
      _ -> throw({:unsupported, "[..]"})
    end
  end

  defp type(["(" | rest]) do
    case types(rest, ")", []) do
      {[], rest} -> {:unit, rest}
      {ts, rest} -> {{:tuple, ts}, rest}
    end
  end

  defp type(["|" | rest]), do: closure_args(rest, [])
  defp type([t | _]), do: throw({:unsupported, inspect(t)})
  defp type([]), do: throw({:unsupported, "end of signature"})

  defp types([close | rest], close, acc), do: {Enum.reverse(acc), rest}
  defp types(["," | rest], close, acc), do: types(rest, close, acc)

  defp types(rest, close, acc) do
    {t, rest} = type(rest)
    types(rest, close, [t | acc])
  end

  defp row([{:id, key}, "{" | rest], key),
    do:
      rest
      |> Enum.take_while(&(&1 != "}"))
      |> Enum.flat_map(&with({:id, n} <- &1, do: [n], else: (_ -> [])))

  defp row([_ | rest], key), do: row(rest, key)
  defp row([], _), do: []

  defp fields(["}" | rest], acc), do: {Enum.reverse(acc), rest}
  defp fields([t | rest], acc) when t in [",", :pub], do: fields(rest, acc)

  defp fields([{:id, name}, ":" | rest], acc) do
    {t, rest} = type(rest)
    fields(rest, [{name, t} | acc])
  end

  defp fields(other, _), do: throw({:unsupported, inspect(Enum.take(other, 3))})

  defp variants(["}" | _], acc), do: Enum.reverse(acc)
  defp variants(["," | rest], acc), do: variants(rest, acc)

  defp variants([{:id, name}, "(" | rest], acc) do
    {ts, rest} = types(rest, ")", [])
    variants(rest, [{name, {:tuple, ts}} | acc])
  end

  defp variants([{:id, name}, "{" | rest], acc) do
    {fs, rest} = fields(rest, [])
    variants(rest, [{name, {:struct, fs}} | acc])
  end

  defp variants([{:id, name} | rest], acc), do: variants(rest, [{name, :unit} | acc])
  defp variants(other, _), do: throw({:unsupported, inspect(Enum.take(other, 3))})
end
