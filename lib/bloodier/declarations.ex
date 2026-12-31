defmodule Bloodier.Declarations do
  @moduledoc false
  # Looks up the types that signatures name. Each gets its full path, and `decls` maps
  # that to its fields or variants.

  import Bloodier.Diagnostic, only: [error!: 4]

  alias Bloodier.{Diagnostic, Toolchain, Type}

  @doc "The name as the user writes it, without the module's own package."
  def short_name(config, name), do: String.replace_prefix(name, config.package <> ".", "")

  @doc """
  Reads the user's package. `sigs` is what `blood map` lists, and `known` has the source of
  each name in it and of every type these mention, or `nil` where there is no such name.
  Asking for all at once matters, because each `blood` command takes a while to start.
  """
  def load(config) do
    %{"sigs" => sigs} =
      Toolchain.blood_json!(
        config.stage,
        ["map", "--sig", "#{config.package}.*", "--limit", "100000"]
      )

    own = for %{"name" => name} = sig <- sigs, sig["kind"] != "fn" or public?(sig), do: name
    text = Enum.map_join(sigs, "\n", & &1["sig"])
    names = own ++ Enum.map(config.refs, &to_string/1) ++ paths(text)
    Map.merge(config, %{sigs: sigs, known: known(config, names, %{})})
  end

  def public?(%{"kind" => "fn", "sig" => "pub fn " <> _}), do: true
  def public?(_), do: false

  defp known(config, names, known) do
    case Enum.flat_map(names, &candidates(&1, config.package)) |> Enum.uniq() do
      [] ->
        known

      asked ->
        found = show(config, asked)
        known = asked |> Map.new(&{&1, nil}) |> Map.merge(known) |> Map.merge(found)

        # Types of packages can mention more of them.
        more =
          for {_, text} <- found,
              text =~ ~r/^\s*(?:pub )?(?:\w+ )?(?:struct|enum) /m,
              name <- paths(text),
              not is_map_key(known, name),
              do: name

        known(config, more, known)
    end
  end

  defp paths(text), do: ~r/\b[A-Za-z_]\w*(?:\.\w+)+/ |> Regex.scan(text) |> List.flatten()

  # What a name can stand for, the nearest first.
  defp candidates(name, ns),
    do: if(String.starts_with?(name, ns <> "."), do: [name], else: ["#{ns}.#{name}", name])

  defp show(config, names) do
    answer = Toolchain.blood_json!(config.stage, ["show" | names])
    # One name is answered by itself.
    items = answer["items"] || if(answer["ok"], do: [answer], else: [])
    for %{"name" => name, "text" => text} <- items, into: %{}, do: {name, text}
  end

  @doc "The doc comment of a function."
  def doc(config, name) do
    [before | _] = config.known |> Map.fetch!(name) |> String.split(~r/^pub fn /m)

    ~r{^/// ?(.*)$}m
    |> Regex.scan(before, capture: :all_but_first)
    |> Enum.join("\n")
  end

  @doc "Gives every named type its full path, and adds its declaration to `decls`."
  def resolve(config, type, decls), do: resolve(config, type, config.package, decls, [])

  defp resolve(config, {:named, name}, ns, decls, seen) do
    {full, text} = lookup(config, name, ns)

    if full in config.refs,
      do: {{:ref, full}, decls},
      else: declared(config, full, text, decls, seen)
  end

  defp resolve(config, {:option, {:option, _}}, _, _, _),
    do:
      error!(
        config,
        :unsupported_type,
        "`Option<Option<..>>` has no Elixir term: both levels would be nil",
        fix: "use a single `Option`, or an enum"
      )

  defp resolve(config, {:option, t}, ns, decls, seen) do
    {t, decls} = resolve(config, t, ns, decls, seen)

    with {:named, name} <- t,
         {:enum, variants} <- decls[name],
         {variant, _} <- Enum.find(variants, &(Macro.underscore(elem(&1, 0)) == "nil")),
         do:
           error!(
             config,
             :unsupported_type,
             "in `Option<#{short_name(config, name)}>`, both `.None` and `.#{variant}` would be nil",
             fix: "rename the variant #{variant}"
           )

    {{:option, t}, decls}
  end

  defp resolve(config, t, ns, decls, seen)
       when is_tuple(t) and elem(t, 0) in [:vec, :slice, :option, :result, :map] do
    [kind | args] = Tuple.to_list(t)
    {args, decls} = Enum.map_reduce(args, decls, &resolve(config, &1, ns, &2, seen))
    {List.to_tuple([kind | args]), decls}
  end

  defp resolve(config, {:fn, args, ret}, ns, decls, seen) do
    {args, decls} =
      Enum.map_reduce(args, decls, fn {mode, t}, decls ->
        {t, decls} = resolve(config, t, ns, decls, seen)
        {{mode, t}, decls}
      end)

    {ret, decls} = resolve(config, ret, ns, decls, seen)
    {{:fn, args, ret}, decls}
  end

  defp resolve(config, {:handle, kind, t}, ns, decls, seen) do
    case resolve(config, t, ns, decls, seen) do
      {{:ref, _} = t, decls} ->
        {{:handle, kind, t}, decls}

      _ ->
        name = Type.render(t)

        error!(config, :unsupported_ref, "`bloodier.#{kind}<#{name}>` needs a type kept in Blood",
          fix: "add it to the list: `refs: [#{inspect(name)}]` in `use Bloodier`"
        )
    end
  end

  defp resolve(config, {:tuple, ts}, ns, decls, seen) do
    {ts, decls} = Enum.map_reduce(ts, decls, &resolve(config, &1, ns, &2, seen))
    {{:tuple, ts}, decls}
  end

  defp resolve(_, t, _, decls, _), do: {t, decls}

  defp declared(config, full, text, decls, seen) do
    if full in seen,
      do:
        error!(
          config,
          :unsupported_type,
          "#{short_name(config, full)} is recursive, which Bloodier cannot convert",
          fix: "pass a flat list of nodes that refer to each other by index"
        )

    if Map.has_key?(decls, full) do
      {{:named, full}, decls}
    else
      inner_ns = full |> String.split(".") |> Enum.drop(-1) |> Enum.join(".")
      each = fn t, decls -> resolve(config, t, inner_ns, decls, [full | seen]) end

      {decl, decls} =
        case parse_decl(config, full, text) do
          {:struct, fields} ->
            {fields, decls} = resolve_fields(fields, decls, each)
            {{:struct, fields}, decls}

          {:enum, variants} ->
            {variants, decls} =
              Enum.map_reduce(variants, decls, fn
                {v, :unit}, decls ->
                  {{v, :unit}, decls}

                {v, {:tuple, ts}}, decls ->
                  {ts, decls} = Enum.map_reduce(ts, decls, each)
                  {{v, {:tuple, ts}}, decls}

                {v, {:struct, fs}}, decls ->
                  {fs, decls} = resolve_fields(fs, decls, each)
                  {{v, {:struct, fs}}, decls}
              end)

            distinct!(config, full, variants)
            {{:enum, variants}, decls}
        end

      {{:named, full}, Map.put(decls, full, decl)}
    end
  end

  # Variants are atoms in snake case, so two names can become one.
  defp distinct!(config, full, variants) do
    for {tag, [one, other | _]} <-
          Enum.group_by(variants, &Macro.underscore(elem(&1, 0)), &elem(&1, 0)),
        do:
          error!(
            config,
            :unsupported_type,
            "in #{short_name(config, full)}, both #{one} and #{other} would be :#{tag}",
            fix: "rename one of them"
          )
  end

  defp resolve_fields(fields, decls, each) do
    Enum.map_reduce(fields, decls, fn {name, t}, decls ->
      {t, decls} = each.(t, decls)
      {{name, t}, decls}
    end)
  end

  @doc "The full name of a type in `refs:`."
  def ref!(config, name) do
    with nil <- find(config, name, config.package) do
      known =
        for %{"kind" => k, "name" => n} <- config.sigs,
            k in ["struct", "enum"],
            do: short_name(config, n)

      best = Diagnostic.similar(name, known)

      fix =
        cond do
          best ->
            "did you mean #{inspect(best)}?"

          known == [] ->
            "declare it in the Blood code, or write the full path of a package's type"

          true ->
            "use one of #{inspect(known)}, or the full path of a package's type"
        end

      error!(config, :unknown_type, "`refs:` names #{name}, which is not a Blood type here",
        fix: fix
      )
    else
      {full, _} -> full
    end
  end

  defp lookup(config, name, ns),
    do: find(config, name, ns) || error!(config, :unknown_type, "cannot find type #{name}", [])

  @doc "The full name and source of what `name` means in namespace `ns`, or `nil`."
  def find(config, name, ns) do
    Enum.find_value(candidates(name, ns), fn full ->
      text = Map.get_lazy(config.known, full, fn -> show(config, [full])[full] end)
      text && {full, text}
    end)
  end

  defp parse_decl(config, full, text) do
    Type.parse_decl(text)
  catch
    {:unsupported, what} ->
      error!(
        config,
        :unsupported_type,
        "#{short_name(config, full)} has a part Bloodier cannot convert, near #{what}",
        fix:
          "use plain fields of concrete types, keep this type out of `pub fn` signatures, or leave its values in Blood with `refs: [\"#{short_name(config, full)}\"]` in `use Bloodier`"
      )
  end

  @doc """
  The Elixir struct for each full type name in `structs:`: its module, and the fields that
  Blood does not have, with their defaults.
  """
  def structs(config, decls) do
    Map.new(config.structs, fn {name, module} ->
      full = "#{config.package}.#{name}"

      if not match?({:struct, _}, decls[full]),
        do:
          error!(
            config,
            :unknown_struct,
            "`structs:` names #{name}, which no `pub fn` signature uses as a struct",
            fix:
              "the structs in use are: #{decls |> Enum.filter(&match?({_, {:struct, _}}, &1)) |> Enum.map_join(", ", &short_name(config, elem(&1, 0)))}"
          )

      {:struct, fields} = decls[full]

      {full,
       {Atom.to_string(module), extra!(config, name, module, Enum.map(fields, &elem(&1, 0)))}}
    end)
  end

  defp extra!(config, name, module, fields) do
    fail = &error!(config, :unknown_struct, &1, at: {:type, to_string(name)}, fix: &2)

    default =
      struct_default(module) ||
        fail.(
          "`structs:` maps #{name} to #{inspect(module)}, which is not a struct",
          "define it with `defstruct`, above the `~B` code if it is in the same module"
        )

    given = for {key, value} <- Map.delete(default, :__struct__), do: {Atom.to_string(key), value}

    with [missing | _] <- fields -- Enum.map(given, &elem(&1, 0)),
         do:
           fail.(
             "#{inspect(module)} has no field for `#{missing}` of #{name}",
             "add :#{missing} to its `defstruct`"
           )

    extra = Enum.reject(given, fn {key, _} -> key in fields end)

    for {key, value} <- extra,
        not (is_atom(value) or is_binary(value) or is_float(value) or value in [[], %{}] or
               (is_integer(value) and abs(value) < 0x7FFFFFFFFFFFFFFF)),
        do:
          fail.(
            "#{inspect(module)} has a field :#{key} that #{name} lacks, and its default #{inspect(value)} cannot be filled in",
            "give it a plain default such as nil, or drop #{name} from `structs:` and convert the map in Elixir"
          )

    Enum.sort(extra)
  end

  defp struct_default(module) do
    cond do
      Module.open?(module) ->
        Module.get_attribute(module, :__struct__)

      match?({:module, _}, Code.ensure_compiled(module)) and
          function_exported?(module, :__struct__, 0) ->
        module.__struct__()

      true ->
        nil
    end
  end

  @doc "A type with its declarations written out, for `Bloodier.Explain`."
  def expand(:view_str, _), do: :str

  def expand({:named, name}, decls) do
    short = Type.short(name)

    case Map.fetch!(decls, name) do
      {:struct, fields} ->
        {:struct, short, expand_fields(fields, decls)}

      {:enum, variants} ->
        {:enum, short,
         Enum.map(variants, fn
           {v, {:tuple, ts}} -> {v, {:tuple, Enum.map(ts, &expand(&1, decls))}}
           {v, {:struct, fs}} -> {v, {:struct, expand_fields(fs, decls)}}
           unit -> unit
         end)}
    end
  end

  def expand({:fn, args, ret}, decls),
    do: {:fn, for({mode, t} <- args, do: {mode, expand(t, decls)}), expand(ret, decls)}

  def expand({:tuple, ts}, decls), do: {:tuple, Enum.map(ts, &expand(&1, decls))}

  def expand(t, decls) when is_tuple(t) and elem(t, 0) != :int do
    [kind | args] = Tuple.to_list(t)
    List.to_tuple([kind | Enum.map(args, &expand(&1, decls))])
  end

  def expand(t, _), do: t

  defp expand_fields(fields, decls), do: for({name, t} <- fields, do: {name, expand(t, decls)})
end
