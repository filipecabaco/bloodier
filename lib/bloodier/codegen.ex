defmodule Bloodier.Codegen do
  @moduledoc false
  # Writes the glue between terms and Blood values. All of it is Blood.
  #
  #   * `Codegen.Blood` writes the functions Erlang calls, one for each `pub fn`, and the table
  #     that lists them.
  #   * `Codegen.Terms` writes the decoders and encoders these use.
  #   * native_support/glue/ has what is the same for every module: `terms.blood` for all, and
  #     `nif.blood` or `port.blood` for what is on the other side.

  alias Bloodier.Codegen.Blood
  alias Bloodier.Type

  def glue_package, do: "bloodier_glue"

  @doc """
  Returns the source and the atoms it uses. `decls` maps a full type name to its parsed
  declaration, `structs` a full type name to an Elixir struct module.

  `opts` has the `module`, the `name` of its library, a `prefix` for its symbols, whether it is
  for a `port?`, whether `slow?` calls are reported, and as `paths` what traps call the source
  and what its users do.
  """
  def generate(fns, decls, structs, opts) do
    refs = refs(fns, decls)
    calls? = Enum.any?(fns, &calls?/1)

    host =
      if opts.port?,
        do: ["Env"],
        else:
          ["Env", "Glue"] ++
            if(refs == [], do: [], else: ["Refs"]) ++ if(calls?, do: ["Tasks"], else: [])

    ctx =
      Map.merge(opts, %{
        decls: decls,
        structs: structs,
        refs: refs,
        host: host,
        modules: modules(structs)
      })

    ctx = Map.put(ctx, :wires, fns |> Enum.with_index() |> Map.new(&Blood.wires(&1, ctx)))

    {bodies, helpers} = Enum.map_reduce(Enum.with_index(fns), %{}, &Blood.function(&1, &2, ctx))
    helpers = helpers |> Enum.sort() |> Enum.map(&elem(&1, 1))
    kept = for {ref, at} <- Enum.with_index(refs), do: Blood.ref(ref, at, ctx)
    code = Enum.join(kept ++ helpers ++ bodies, "\n")

    # Atoms are found in the finished code, so nothing unused is made.
    used = ~r/\bk\.a_(\w+)/ |> Regex.scan(code) |> Enum.map(&List.last/1)
    atoms = Enum.uniq(["ok", "nil" | used]) -- ["true", "false"]
    parts = %{module: opts.module, fns: fns, atoms: atoms, modules: ctx.modules}
    {Blood.file(code, parts, ctx), atoms ++ ctx.modules}
  end

  # The names in `structs:` that Blood does not know: modules, and further fields with defaults.
  defp modules(structs) do
    found =
      for {_, {module, extra}} <- structs do
        [
          module
          | Enum.flat_map(extra, fn {key, v} ->
              [key | if(is_atom(v), do: [Atom.to_string(v)], else: [])]
            end)
        ]
      end

    if found == [], do: [], else: Enum.uniq(["__struct__" | List.flatten(found)])
  end

  @doc "The types kept in Blood, and whether any function changes them."
  def refs(fns, decls) do
    uses =
      for f <- fns,
          p <- [%{type: f.ret, mode: :view} | f.params],
          t <- Type.all(p.type, decls),
          use = ref_use(t, p.mode),
          do: use

    for {name, uses} <- Enum.group_by(uses, &elem(&1, 0), &elem(&1, 1)),
        do: %{name: name, id: ref_id(name), mut?: Enum.any?(uses)}
  end

  defp ref_use({:ref, name}, mode), do: {name, mode == :mut}
  defp ref_use({:handle, kind, {:ref, name}}, _), do: {name, kind == "RefMut"}
  defp ref_use(_, _), do: nil

  @doc "Whether the values of a kept type sit behind a lock, because some function changes them."
  def locked?(refs, name), do: Enum.any?(refs, &(&1.name == name and &1.mut?))

  @doc "Whether a call of `f` itself takes a lock, and might have to wait for it."
  def waits?(f, refs),
    do: Enum.any?(f.params, &(match?({:ref, _}, &1.type) and locked?(refs, elem(&1.type, 1))))

  @doc "The number that names a kept type in generated code."
  def ref_id(name), do: :erlang.phash2(name)

  @doc "Whether the function takes one from Elixir."
  def calls?(f), do: Enum.any?(f.params, &match?({:fn, _, _}, &1.type))
end
