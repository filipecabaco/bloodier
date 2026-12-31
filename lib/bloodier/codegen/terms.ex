defmodule Bloodier.Codegen.Terms do
  @moduledoc false
  # Decoders and encoders: Blood functions that turn a term into a value and back.
  #
  # Each function here takes `hs`, the helpers written so far by name, and returns it
  # with what it added. So a type used twice still gets one decoder. What is the same for
  # every module is in native_support/glue/terms.blood.

  import Bloodier.Type, only: [is_scalar: 1, is_numeric: 1, is_list_kind: 1]
  import Bloodier.Codegen, only: [ref_id: 1]

  alias Bloodier.Type

  @byte {:int, "u8"}
  @map {:map, nil}

  # What a value is while its parts are read or built: numbers stay, the rest are terms.
  defp wire(t) when is_scalar(t), do: Type.render(t)
  defp wire(_), do: "u64"

  @doc "The value a variable starts with, given its type as source."
  def zero(w) when w in ["f32", "f64"], do: "0.0"
  def zero("bool"), do: "false"
  def zero(_), do: "0"

  # -- numbers and booleans -------------------------------------------------

  @doc "The start of a call that reads a `t`, up to where the result goes, and the type of that."
  def get({:int, "i" <> bits}, from), do: {"get_int(env, #{from}, #{bits}", "i64"}
  def get({:int, "u" <> bits}, from), do: {"get_uint(env, #{from}, #{bits}", "u64"}
  def get(:f64, from), do: {"get_f64(env, #{from}", "f64"}
  def get(:f32, from), do: {"get_f32(env, #{from}", "f64"}
  def get(:bool, from), do: {"get_bool(k, #{from}", "bool"}

  @doc "What makes the declared type of the one `get/2` reads."
  def narrow({:int, int}) when int not in ["i64", "u64"], do: ".to_#{int}()"
  def narrow(:f32), do: ".to_f32()"
  def narrow(_), do: ""

  @doc "The term for a number or boolean, or for what already is a term."
  def make({:int, "i64"}, v), do: "Env.make_int64(env, #{v})"
  def make({:int, "u64"}, v), do: "Env.make_uint64(env, #{v})"
  def make({:int, "i" <> _}, v), do: "Env.make_int64(env, #{v}.to_i64())"
  def make({:int, _}, v), do: "Env.make_uint64(env, #{v}.to_u64())"
  def make(:f64, v), do: "f64_term(env, k, #{v})"
  def make(:f32, v), do: "f64_term(env, k, #{v}.to_f64())"
  def make(:bool, v), do: "bool_term(k, #{v})"
  def make(_, v), do: v

  @doc "The function that reads a list of numbers, `:nums`, or makes one, `:list`."
  def numbers(what, t, hs) do
    type = Type.render(t)
    name = "#{what}_#{type}"
    {name, Map.put_new_lazy(hs, name, fn -> numbers_body(what, name, t, type) end)}
  end

  # The list is walked once, since asking for its length first would walk it twice.
  defp numbers_body(:nums, name, t, type) do
    {get, wide} = get(t, "h")

    """
    fn #{name}(env: u64, t: u64) -> Vec<#{type}> needs { Env } fails { BadTerm } {
        let out: Vec<#{type}> = []
        let rest = t
        let h: u64 = 0
        let next: u64 = 0
        let v: #{wide} = #{zero(wide)}
        while Env.get_list_cell(env, rest, mut h, mut next) != 0 {
            if !#{get}, mut v) { fail BadTerm {} }
            out.push(v#{narrow(t)})
            rest = next
        }
        if Env.is_empty_list(env, rest) == 0 { fail BadTerm {} }
        out
    }
    """
  end

  defp numbers_body(:list, name, t, type) do
    """
    fn #{name}(env: u64, k: Atoms, v: [#{type}]) -> u64 needs { Env } {
        let terms = Vec.with_capacity<u64>(v.len())
        for x in v { terms.push(#{make(t, "x")}) }
        Env.make_list(env, terms)
    }
    """
  end

  # -- shapes ---------------------------------------------------------------

  # A shape is what holds fields: a map, which can be some struct, or a tuple, which can start
  # with a tag. Each in use has one function that reads it, and one that builds it.

  # Names are in camel case in Blood, and atoms in snake case.
  defp atom(name), do: "k.a_#{Macro.underscore(name)}"
  defp pair(a, b), do: "pair(env, #{a}, #{b})"

  # Fields are bound under names of their own, since one may be called `env`.
  defp names(fields),
    do: " { #{Enum.map_join(fields, ", ", fn {f, _} -> "#{f}: #{bound(f)}" end)} }"

  defp bound(field), do: "f_#{field}"

  # The parts of a tuple are fields too, called by their place.
  defp places(ts), do: for({t, i} <- Enum.with_index(ts), do: {"#{i}", t})
  defp binds(ts), do: "(#{Enum.map_join(places(ts), ", ", &bound(elem(&1, 0)))})"

  # An expression that builds a shape, where `access` says how to get at a field.
  defp build(shape, fields, access, hs, ctx) do
    name = "mk_#{:erlang.phash2({shape, fields})}"
    hs = Map.put_new_lazy(hs, name, fn -> builder(name, shape, fields, ctx) end)

    {values, hs} =
      Enum.map_reduce(fields, hs, fn
        {field, t}, hs when is_scalar(t) ->
          {", #{access.(field)}", hs}

        {field, t}, hs ->
          {e, hs} = encoder(t, hs, ctx)
          {", #{e}(env, k, #{move(t, ctx)}#{access.(field)})", hs}
      end)

    {"#{name}(env, k#{values})", hs}
  end

  defp builder(name, shape, fields, ctx) do
    params = for {{_, t}, i} <- Enum.with_index(fields), do: ", f#{i}: #{wire(t)}"
    terms = for {{_, t}, i} <- Enum.with_index(fields), do: make(t, "f#{i}")

    "fn #{name}(env: u64, k: Atoms#{params}) -> u64 needs { Env } {\n#{built(shape, fields, terms, ctx)}}\n"
  end

  defp built({:tuple, tag}, _, terms, _) do
    els = if(tag, do: [atom(tag)], else: []) ++ terms
    "#{array("els", els)}    Env.make_tuple(env, els, #{length(els)})\n"
  end

  defp built({:map, struct}, fields, terms, ctx) do
    own = for {{field, _}, term} <- Enum.zip(fields, terms), do: {"k.a_#{field}", term}

    case Enum.unzip(extra(struct, ctx) ++ own) do
      {[], []} ->
        "    Env.make_new_map(env)\n"

      {keys, values} ->
        "#{array("keys", keys)}#{array("values", values)}    map_term(env, keys, values)\n"
    end
  end

  defp array(name, items),
    do: "    let #{name}: [u64; #{length(items)}] = [#{Enum.join(items, ", ")}]\n"

  # What an Elixir struct has besides the fields that Blood knows.
  defp extra(nil, _), do: []

  defp extra({module, more}, ctx) do
    [
      {any_atom("__struct__", ctx), any_atom(module, ctx)}
      | for({key, v} <- more, do: {any_atom(key, ctx), default(v, ctx)})
    ]
  end

  # Atoms that are no names in Blood have a number.
  defp any_atom(text, ctx), do: "k.m_#{Enum.find_index(ctx.modules, &(&1 == text))}"

  defp default(v, ctx) when is_atom(v), do: any_atom(Atom.to_string(v), ctx)
  defp default(v, _) when is_integer(v), do: "Env.make_int64(env, #{v})"
  defp default(v, _) when is_float(v), do: "Env.make_double(env, #{v})"
  defp default([], _), do: "Env.make_list(env, Vec.new<u64>())"
  defp default(v, _) when is_map(v), do: "Env.make_new_map(env)"

  defp default(v, _) when is_binary(v),
    do: "bytes_term(env, [#{v |> :binary.bin_to_list() |> Enum.join(", ")}])"

  # What reads a shape from the term `from`: statements that declare its variables, a call
  # that fills them and says whether the term is one, and an expression per field.
  defp read(shape, fields, from, prefix, hs, ctx) do
    name = "rd_#{:erlang.phash2({shape, fields})}"
    hs = Map.put_new_lazy(hs, name, fn -> reader(name, shape, fields) end)
    vars = for {{_, t}, i} <- Enum.with_index(fields), do: {"#{prefix}#{i}", wire(t)}
    lets = for {v, w} <- vars, do: "    let #{v}: #{w} = #{zero(w)}\n"
    call = "#{name}(env, k, #{from}#{for {v, _} <- vars, do: ", mut #{v}"})"

    {values, hs} =
      fields
      |> Enum.zip(vars)
      |> Enum.map_reduce(hs, fn
        {{_, t}, {v, _}}, hs when is_scalar(t) or t == :term ->
          {v, hs}

        {{_, t}, {v, _}}, hs ->
          {d, hs} = decoder(t, hs, ctx)
          {"#{d}(env, k, #{v})?", hs}
      end)

    {lets, call, values, hs}
  end

  defp reader(name, shape, fields) do
    numbered = Enum.with_index(fields)
    params = for {{_, t}, i} <- numbered, do: ", mut f#{i}: #{wire(t)}"

    "fn #{name}(env: u64, k: Atoms, t: u64#{params}) -> bool needs { Env } {\n#{fields_of(shape, numbered)}    true\n}\n"
  end

  defp fields_of({:map, _}, []), do: "    if Env.is_map(env, t) == 0 { return false }\n"

  defp fields_of({:map, _}, fields) do
    [
      "    let v: u64 = 0\n"
      | for {{field, t}, i} <- fields do
          "    if Env.get_map_value(env, t, k.a_#{field}, mut v) == 0 { return false }\n#{field(t, "v", i)}"
        end
    ]
  end

  defp fields_of({:tuple, tag}, fields) do
    first = if tag, do: 1, else: 0
    n = length(fields) + first
    other = if tag, do: " || els[0] != #{atom(tag)}", else: ""

    [
      "    let els: [u64; #{n}] = [0; #{n}]\n    if !get_tuple(env, t, mut els)#{other} { return false }\n"
      | for({{_, t}, i} <- fields, do: field(t, "els[#{i + first}]", i))
    ]
  end

  defp field(t, from, i) when is_scalar(t) do
    {get, wide} = get(t, from)

    "    let w#{i}: #{wide} = #{zero(wide)}\n    if !#{get}, mut w#{i}) { return false }\n    f#{i} = w#{i}#{narrow(t)}\n"
  end

  defp field(_, from, i), do: "    f#{i} = #{from}\n"

  defp struct_of(name, fields, values) do
    set = Enum.zip_with(fields, values, fn {f, _}, v -> "#{f}: #{v}" end)
    "#{name} { #{Enum.join(set, ", ")} }"
  end

  # -- failures -------------------------------------------------------------

  # `fail` values become `{:error, reason}`: enums as they encode anywhere else,
  # structs as `{:snake_name, %{fields}}` or a bare atom when they have none.
  @doc "The `catch` arms for one type of failure."
  def fail_arms({:named, name}, hs, ctx) do
    case Map.fetch!(ctx.decls, name) do
      {:enum, variants} ->
        Enum.map_reduce(variants, hs, fn v, hs ->
          {pattern, expr, hs} = variant_encoder(v, hs, ctx)
          {"        #{name}#{pattern} => #{error(expr)}\n", hs}
        end)

      {:struct, []} ->
        {["        #{name} { .. } => #{error(atom(Type.short(name)))}\n"], hs}

      {:struct, fields} ->
        {map, hs} = build(@map, fields, &bound/1, hs, ctx)
        {["        #{name}#{names(fields)} => #{error(pair(atom(Type.short(name)), map))}\n"], hs}
    end
  end

  defp error(reason), do: pair("k.a_error", reason)

  # -- helpers --------------------------------------------------------------

  @doc "The function that reads a `t` from a term."
  def decoder(t, hs, _)
      when is_list_kind(elem(t, 0)) and is_numeric(elem(t, 1)) and t != {:vec, @byte} and
             t != {:slice, @byte} do
    {name, hs} = numbers(:nums, elem(t, 1), hs)
    text = Type.render(t)
    own = "dec_#{mangle(text)}"

    {own,
     Map.put_new(
       hs,
       own,
       "fn #{own}(env: u64, k: Atoms, t: u64) -> #{text} needs { Env } fails { BadTerm } { #{name}(env, t)? }\n"
     )}
  end

  def decoder(t, hs, ctx), do: helper("dec", t, hs, ctx, &decode_body/3)

  @doc "The function that makes a term from a `t`."
  def encoder({:ref, name}, hs, _), do: {"ref_new_#{ref_id(name)}", hs}

  def encoder({k, t}, hs, _) when is_list_kind(k) and is_numeric(t) and t != @byte,
    do: numbers(:list, t, hs)

  def encoder(t, hs, ctx), do: helper("enc", t, hs, ctx, &encode_body/3)

  @doc "The function that calls one of Elixir's."
  def callback(t, hs, ctx), do: helper("call", t, hs, ctx, &call_body/3)

  defp helper(prefix, t, hs, ctx, fun) do
    text = if prefix == "enc", do: Type.param(t), else: Type.render(t)
    name = "#{prefix}_#{mangle(text)}"

    if Map.has_key?(hs, name) do
      {name, hs}
    else
      {body, hs} = fun.(t, hs, ctx)
      needs = "needs { #{Enum.join(ctx.host, ", ")} }"

      head =
        case prefix do
          "dec" ->
            "fn #{name}(env: u64, k: Atoms, t: u64) -> #{Type.render(t)} #{needs} fails { BadTerm }"

          "enc" ->
            "fn #{name}(env: u64, k: Atoms, #{move(t, ctx)}v: #{Type.param(t)}) -> u64 #{needs}"

          "call" ->
            {:fn, args, ret} = t
            given = for {{_, t}, i} <- Enum.with_index(args), do: ", c#{i}: #{Type.param(t)}"

            "fn #{name}(env: u64, k: Atoms, at: u32#{given}) -> #{Type.render(ret)} #{needs}"
        end

      {name, Map.put(hs, name, "#{head} {\n#{body}}\n")}
    end
  end

  defp mangle(text),
    do:
      "#{text |> String.replace(~r/[^A-Za-z0-9]+/, "_") |> String.downcase()}_#{:erlang.phash2(text)}"

  # Elixir has no say in when Blood ends, so a function that raises, or returns something
  # else, traps here, and `trapped` or Elixir words the error.
  defp call_body({:fn, args, ret}, hs, ctx) do
    {terms, hs} =
      args
      |> Enum.with_index()
      |> Enum.map_reduce(hs, fn {{_, t}, i}, hs ->
        {e, hs} = encoder(t, hs, ctx)
        {"#{e}(into, k, c#{i})", hs}
      end)

    {result, hs} =
      if ret == :unit do
        {"", hs}
      else
        {d, hs} = decoder(ret, hs, ctx)

        {"""
             let r = #{d}(call_env(env, k), k, t) catch { BadTerm { .. } => {
                 note(env, k, REFUSED + at.to_i64())
                 never<#{Type.render(ret)}>()
             } }
         """, hs}
      end

    list = if terms == [], do: "Vec.new<u64>()", else: "[#{Enum.join(terms, ", ")}]"

    {"""
         let into = call_open(env, k)
         let given: Vec<u64> = #{list}
         let t = call(env, k, at, Env.make_list(into, given))
         assert t != 0
     #{result}    call_close(k)
     #{if ret != :unit, do: "    r\n"}
     """, hs}
  end

  # -- decoders -------------------------------------------------------------

  defp decode_body(t, hs, _) when is_scalar(t) do
    {get, wide} = get(t, "t")

    {"    let v: #{wide} = #{zero(wide)}\n#{must("#{get}, mut v)")}    v#{narrow(t)}\n", hs}
  end

  defp decode_body(:str, hs, _), do: {"    get_str(env, t)?\n", hs}

  defp decode_body({k, @byte}, hs, _) when is_list_kind(k), do: {"    get_bytes(env, t)?\n", hs}

  defp decode_body({k, t}, hs, ctx) when is_list_kind(k) do
    {el, hs} = decoder(t, hs, ctx)

    {"""
         let terms = get_list(env, t)?
         let out = Vec.with_capacity<#{Type.render(t)}>(terms.len())
         for h in terms { out.push(#{el}(env, k, h)?) }
         out
     """, hs}
  end

  defp decode_body({:map, key, v}, hs, ctx) do
    {dk, hs} = decoder(key, hs, ctx)
    {dv, hs} = decoder(v, hs, ctx)

    {"""
         let terms = get_pairs(env, t)?
         let out = Map.with_capacity<#{Type.render(key)}, #{Type.render(v)}>(terms.len() / 2)
         let i: u64 = 0
         while i < terms.len() {
             let key = #{dk}(env, k, terms[i])?
             let v = #{dv}(env, k, terms[i + 1])?
             out.insert(move key, move v)
             i += 2
         }
         out
     """, hs}
  end

  defp decode_body({:option, t}, hs, ctx) do
    {d, hs} = decoder(t, hs, ctx)
    {"    if t == k.a_nil { return .None }\n    .Some(#{d}(env, k, t)?)\n", hs}
  end

  defp decode_body({:tuple, ts}, hs, ctx) do
    {lets, call, values, hs} = read({:tuple, nil}, places(ts), "t", "p", hs, ctx)
    {"#{lets}#{must(call)}    (#{Enum.join(values, ", ")})\n", hs}
  end

  defp decode_body({:named, name}, hs, ctx) do
    case Map.fetch!(ctx.decls, name) do
      {:struct, fields} ->
        {lets, call, values, hs} = read(@map, fields, "t", "p", hs, ctx)
        {"#{lets}#{must(call)}    #{struct_of(name, fields, values)}\n", hs}

      {:enum, variants} ->
        {arms, hs} = Enum.map_reduce(variants, hs, &variant_decoder(&1, &2, name, ctx))
        {"#{arms}    fail BadTerm {}\n", hs}
    end
  end

  defp decode_body({:handle, kind, {:ref, name}}, hs, _) do
    make = if kind == "Ref", do: "glue_ref", else: "glue_ref_mut"

    {"""
         let shard: u64 = 0
         let key: u64 = 0
         if !ref_get_#{ref_id(name)}(env, k, t, mut shard, mut key) { fail BadTerm {} }
         bloodier.#{make}<#{name}>(shard, key)
     """, hs}
  end

  defp must(call), do: "    if !#{call} { fail BadTerm {} }\n"

  defp variant_decoder({v, :unit}, hs, name, _),
    do: {"    if t == #{atom(v)} { return #{name}.#{v} }\n", hs}

  defp variant_decoder({v, {:tuple, ts}}, hs, name, ctx) do
    {lets, call, values, hs} = read({:tuple, v}, places(ts), "t", "p", hs, ctx)
    {"#{lets}    if #{call} { return #{name}.#{v}(#{Enum.join(values, ", ")}) }\n", hs}
  end

  defp variant_decoder({v, {:struct, fields}}, hs, name, ctx) do
    {lets, call, [map], hs} = read({:tuple, v}, [{"0", :term}], "t", "m", hs, ctx)
    {inner, fill, values, hs} = read(@map, fields, map, "p", hs, ctx)

    {"""
     #{lets}    if #{call} {
     #{inner}#{must(fill)}        return #{struct_of("#{name}.#{v}", fields, values)}
         }
     """, hs}
  end

  # -- encoders -------------------------------------------------------------

  # A value to keep moves into its store, so whatever holds one is taken apart by `move`.
  # Everything else is only read.
  def move(t, ctx),
    do: if(Type.find(t, ctx.decls, &match?({:ref, _}, &1)), do: "move ", else: "")

  defp encode_body(:unit, hs, _), do: {"    k.a_ok\n", hs}
  defp encode_body(t, hs, _) when is_scalar(t), do: {"    #{make(t, "v")}\n", hs}

  # `str` lends its bytes, so neither needs a copy in Blood first.
  defp encode_body(t, hs, _) when t in [:str, {:vec, @byte}, {:slice, @byte}],
    do: {"    bytes_term(env, v)\n", hs}

  # One buffer in Erlang's external format, so Erlang allocates once and not per
  # string. Long strings go one by one, since the buffer would copy them twice.
  defp encode_body({k, t}, hs, _) when is_list_kind(k) and t in [:str, {:vec, @byte}] do
    {"""
         let total: u64 = 0
         for x in v { total += x.len() }
         if total > v.len() * 64 || v.len() < 8 {
             let terms = Vec.with_capacity<u64>(v.len())
             for x in v { terms.push(bytes_term(env, x)) }
             return Env.make_list(env, terms)
         }
         let b = std.bytes.Bytes.with_capacity(total + v.len() * 5 + 7)
         b.push_byte(131)
         b.push_byte(108)
         b.push_u32_be(v.len().to_u32())
         for x in v {
             b.push_byte(109)
             b.push_u32_be(x.len().to_u32())
             b.push_#{if t == :str, do: "str", else: "bytes"}(x)
         }
         b.push_byte(106)
         etf_term(env, b.view_of())
     """, hs}
  end

  defp encode_body({k, t}, hs, ctx) when is_list_kind(k) do
    {e, hs} = encoder(t, hs, ctx)

    {"""
         let terms = Vec.with_capacity<u64>(v.len())
         for x in #{move(t, ctx)}v { terms.push(#{e}(env, k, #{move(t, ctx)}x)) }
         Env.make_list(env, terms)
     """, hs}
  end

  # The same reference again, for a value the function was lent.
  defp encode_body({:handle, kind, {:ref, name}}, hs, _) do
    again = if kind == "Ref", do: "glue_again", else: "glue_again_mut"
    {"    ref_add_#{ref_id(name)}(env, k, bloodier.#{again}<#{name}>(v))\n", hs}
  end

  defp encode_body({:map, key, val} = t, hs, ctx) do
    {ek, hs} = encoder(key, hs, ctx)
    {ev, hs} = encoder(val, hs, ctx)

    fill =
      if move(t, ctx) == "",
        do:
          "for key in v.keys_view() { keys.push(#{ek}(env, k, key)) }\n    for x in v.values_view() { values.push(#{ev}(env, k, x)) }",
        else:
          "for (key, x) in move v.into_entries() {\n        keys.push(#{ek}(env, k, key))\n        values.push(#{ev}(env, k, #{move(val, ctx)}x))\n    }"

    {"""
         if v.len() == 0 { return Env.make_new_map(env) }
         let keys = Vec.with_capacity<u64>(v.len())
         let values = Vec.with_capacity<u64>(v.len())
         #{fill}
         map_term(env, keys, values)
     """, hs}
  end

  defp encode_body({:option, t}, hs, ctx) do
    {e, hs} = encoder(t, hs, ctx)
    m = move(t, ctx)
    {"    match #{m}v { .Some(x) => #{e}(env, k, #{m}x), .None => k.a_nil }\n", hs}
  end

  defp encode_body({:result, t, err} = whole, hs, ctx) do
    {eo, hs} = encoder(t, hs, ctx)
    {ee, hs} = encoder(err, hs, ctx)

    ok = pair("k.a_ok", "#{eo}(env, k, #{move(t, ctx)}x)")
    err = error("#{ee}(env, k, #{move(err, ctx)}x)")
    {"    match #{move(whole, ctx)}v { .Ok(x) => #{ok}, .Err(x) => #{err} }\n", hs}
  end

  defp encode_body({:tuple, ts} = t, hs, ctx) do
    {tuple, hs} = build({:tuple, nil}, places(ts), &bound/1, hs, ctx)
    {"    let #{binds(ts)} = #{move(t, ctx)}v\n    #{tuple}\n", hs}
  end

  defp encode_body({:named, name} = t, hs, ctx) do
    move = move(t, ctx)

    case Map.fetch!(ctx.decls, name) do
      {:struct, fields} when move != "" ->
        {map, hs} = build({:map, ctx.structs[name]}, fields, &bound/1, hs, ctx)
        {"    let #{name}#{names(fields)} = move v\n    #{map}\n", hs}

      {:struct, fields} ->
        {map, hs} = build({:map, ctx.structs[name]}, fields, &"v.#{&1}", hs, ctx)
        {"    #{map}\n", hs}

      {:enum, variants} ->
        {arms, hs} =
          Enum.map_reduce(variants, hs, fn v, hs ->
            {pattern, expr, hs} = variant_encoder(v, hs, ctx)
            {"        #{pattern} => #{expr}\n", hs}
          end)

        {"    match #{move}v {\n#{arms}    }\n", hs}
    end
  end

  defp variant_encoder({v, :unit}, hs, _), do: {".#{v}", atom(v), hs}

  defp variant_encoder({v, {:tuple, ts}}, hs, ctx) do
    {tuple, hs} = build({:tuple, v}, places(ts), &bound/1, hs, ctx)
    {".#{v}#{binds(ts)}", tuple, hs}
  end

  defp variant_encoder({v, {:struct, fields}}, hs, ctx) do
    {map, hs} = build(@map, fields, &bound/1, hs, ctx)
    {".#{v}#{names(fields)}", pair(atom(v), map), hs}
  end
end
