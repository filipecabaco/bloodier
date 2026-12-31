defmodule Bloodier.Signatures do
  @moduledoc false
  # Reads a module's public functions back from the Blood compiler, and refuses, with a
  # reason, those that Elixir could not call safely.

  import Bloodier.Declarations, only: [short_name: 2]
  import Bloodier.Diagnostic, only: [error!: 4]
  import Bloodier.Type, only: [is_numeric: 1]

  alias Bloodier.{Codegen, Declarations, Diagnostic, Type}

  @services %{
    fs: "std.sys.Fs",
    net: "std.sys.Net",
    env: "std.sys.Env",
    clock: "std.sys.Clock",
    random: "std.sys.Random",
    process: "std.sys.Process",
    stdio: "std.sys.Stdio",
    threads: "std.tasks.Tasks"
  }
  # Reading a clock or random bytes does not block, so it does not need a dirty scheduler.
  @quick ~w(std.sys.Clock std.sys.Random std.sys.Env)

  # Words that Elixir cannot have as the name of a function.
  @reserved ~w(end do fn true false nil when and or not in after else rescue catch
               __info__ module_info behaviour_info)

  @doc "What `allow:` can list."
  def capabilities, do: [:ffi | Map.keys(@services)]

  @doc "The `allow:` entry for a Blood service, or `nil`."
  def capability(service),
    do: Enum.find_value(@services, fn {cap, s} -> if s == service, do: cap end)

  @doc "The public functions, and the declarations of the types they use."
  def read(config) do
    public =
      for %{"sig" => sig, "name" => name} = f <- config.sigs,
          Declarations.public?(f),
          short_name(config, name) =~ ~r/^[a-z_][A-Za-z0-9_]*$/,
          do: {name, sig}

    if public == [],
      do:
        error!(
          config,
          :no_functions,
          "no `pub fn` found, so there is nothing to call from Elixir",
          fix: "write `pub fn` on the functions Elixir should call"
        )

    {fns, decls} =
      Enum.map_reduce(public, %{}, fn {name, sig}, decls ->
        case Type.parse_fn(sig) do
          {:ok, f} ->
            describe(config, f, Declarations.doc(config, name), decls)

          {:error, why} ->
            error!(config, :unsupported_type, why,
              at: Type.short(name),
              fix:
                if(why =~ "near `view`",
                  do: "take `str`, or `[T]` for a list. Both are read in place already",
                  else:
                    "use a concrete type Elixir has, or drop `pub` if Elixir should not call it"
                )
            )
        end
      end)

    for {name, _} <- config.nifs, name not in Enum.map(fns, &String.to_atom(&1.short)) do
      error!(
        config,
        :unknown_function,
        "`nifs:` configures #{name}, but there is no `pub fn #{name}`",
        fix: "the functions are: #{Enum.map_join(fns, ", ", & &1.short)}"
      )
    end

    if config.state do
      {Enum.map(fns, &Map.put(&1, :state, state!(config, &1, fns, decls))), decls}
    else
      refs = Codegen.refs(fns, decls)

      for f <- fns do
        handles!(config, f, refs, decls)
        waits!(config, f, refs, decls)
      end

      {fns, decls}
    end
  end

  defp schedule!(_, _, schedule, _) when schedule in [:normal, :dirty_cpu, :dirty_io], do: :ok

  defp schedule!(config, short, {:dirty_cpu, above: n}, params) when is_integer(n) and n > 0 do
    if not Enum.any?(params, &Type.sized?(&1.type)),
      do:
        error!(
          config,
          :unknown_option,
          "`above:` goes by the size of the arguments, and #{short} takes no binary, list or map",
          at: short,
          fix: "use `schedule: :dirty_cpu` if it is slow, and leave it out if not"
        )
  end

  defp schedule!(config, short, schedule, _),
    do:
      error!(config, :unknown_option, "unknown schedule #{inspect(schedule)}",
        at: short,
        fix: "use :normal, :dirty_cpu, :dirty_io or `{:dirty_cpu, above: 16_384}`"
      )

  defp describe(config, f, doc, decls) do
    short = Type.short(f.name)

    if short in @reserved or (config.port && short == "child_spec"),
      do:
        error!(config, :unsupported_name, "Elixir cannot have a function called #{short}",
          at: short,
          fix: "give it another name, or drop `pub` if Elixir should not call it"
        )

    opts = Keyword.get(config.nifs, String.to_atom(short), [])
    needs = Enum.map(f.needs, &service!(config, short, &1))

    {params, decls} =
      Enum.map_reduce(f.params, decls, fn p, decls ->
        {t, decls} = Declarations.resolve(config, p.type, decls)

        if match?({:result, _, _}, t),
          do:
            error!(config, :unsupported_type, "`Result` is supported only as a return type",
              at: short,
              fix: "take the value itself, or an `Option`"
            )

        {%{p | type: t}, decls}
      end)

    f = edited(config, short, f, params)
    for p <- params, do: advise(config, short, p)

    for p <- params, inner <- borrowed(p.type), do: no_slice!(config, short, inner, decls)

    if match?({:slice, _}, f.ret),
      do:
        error!(
          config,
          :unsupported_type,
          "#{short} returns a borrowed slice, which would not outlive the call",
          at: short,
          fix: "return a `Vec`, for example with `.to_vec()`"
        )

    {ret, decls} = Declarations.resolve(config, f.ret, decls)
    if not match?({:fn, _, _}, ret), do: no_slice!(config, short, ret, decls)

    {fails, decls} =
      Enum.map_reduce(f.fails, decls, &Declarations.resolve(config, {:named, &1}, &2))

    for p <- params, do: whole_ref!(config, short, p.type, p.mode, decls)
    for t <- fails, do: whole_ref!(config, short, t, :fails, decls)

    callback!(config, short, params, ret, opts)

    max_steps = Keyword.get(opts, :max_steps, config.max_steps)

    if max_steps && "std.tasks.Tasks" in needs,
      do:
        error!(
          config,
          :unknown_option,
          "`max_steps:` cannot stop #{short}, whose parallel loops would all finish first",
          at: short,
          fix:
            "turn it off with `nifs: [#{short}: [max_steps: nil]]`, and to limit the time run it with `port: [timeout: ..]`"
        )

    schedule =
      opts[:schedule] ||
        case needs -- @quick do
          # Its code takes locks itself, and may have to wait.
          [] -> if(locks?(params, decls), do: :dirty_cpu, else: :normal)
          ["std.tasks.Tasks"] -> :dirty_cpu
          _ -> :dirty_io
        end

    schedule!(config, short, schedule, params)

    edited = Enum.find(params, &Type.edited?/1)
    spec = Type.spec(if edited, do: edited.type, else: ret)

    errors = fails |> Enum.map(&Type.error_spec(&1, decls)) |> Enum.uniq() |> Enum.join(" | ")

    spec =
      cond do
        fails == [] -> spec
        ret == :unit and edited == nil -> ":ok | {:error, #{errors}}"
        true -> "{:ok, #{spec}} | {:error, #{errors}}"
      end

    f = %{
      name: f.name,
      short: short,
      params: params,
      ret: ret,
      fails: fails,
      needs: needs,
      schedule: schedule,
      max_steps: max_steps,
      doc: doc,
      typedefs: typedefs(config, [ret | fails ++ Enum.map(params, & &1.type)], decls),
      types: Enum.map(params, &Declarations.expand(&1.type, decls)),
      spec: "#{short}(#{Enum.map_join(params, ", ", &Type.spec(&1.type))}) :: #{spec}"
    }

    {f, decls}
  end

  defp locks?(params, decls),
    do:
      Enum.any?(
        params,
        &Type.find(&1.type, decls, fn t -> match?({:handle, "RefMut", _}, t) or nil end)
      )

  # A way to fail that is a struct becomes a tuple, so it has no type of its own.
  defp typedefs(config, types, decls) do
    structs =
      Map.new(config.structs, fn {name, module} ->
        {"#{config.package}.#{name}", Atom.to_string(module)}
      end)

    Type.typedefs(types, decls, structs)
  end

  # The parts of a parameter that own what they hold. Only the parameter itself, or one of
  # a function it takes, can be a slice.
  defp borrowed({:slice, t}), do: [t]
  defp borrowed({:fn, args, _}), do: Enum.flat_map(args, fn {_, t} -> borrowed(t) end)
  defp borrowed(t), do: [t]

  defp no_slice!(config, fun, type, decls) do
    slice = Type.find(type, decls, &if(match?({:slice, _}, &1), do: &1))

    if slice,
      do:
        error!(
          config,
          :unsupported_type,
          "#{fun} has the slice `#{Type.param(slice)}` inside another type, and nothing would own it",
          at: fun,
          fix: "write `#{Type.render(slice)}` there"
        )
  end

  # C functions the crate declares. `allow: [:ffi]` let the crate in, and them with it.
  defp extern(config, name) do
    with true <- :ffi in config.allow,
         {full, text} <- Declarations.find(config, name, config.package),
         true <- text =~ ~r/\bextern service\b/ do
      {:extern, full}
    else
      _ -> nil
    end
  end

  defp whole_ref!(config, fun, {:ref, name}, :move, _) do
    error!(
      config,
      :unsupported_ref,
      "#{fun} takes #{short_name(config, name)} by `move`, but Elixir still holds the reference",
      at: fun,
      fix: "drop `move` to read it, or write `mut` to change it in place"
    )
  end

  defp whole_ref!(_, _, {:ref, _}, mode, _) when mode != :fails, do: :ok

  defp whole_ref!(config, fun, type, mode, decls) do
    owned = Type.find(type, decls, &if(match?({:ref, _}, &1), do: elem(&1, 1)))
    any = owned || Type.find(type, decls, &if(match?({:handle, _, _}, &1), do: "bloodier.Ref"))

    cond do
      mode == :fails and any ->
        error!(
          config,
          :unsupported_ref,
          "#{fun} fails with a value that holds #{short_name(config, any)}",
          at: fun,
          fix: "return it instead, for example inside a `Result` or an enum"
        )

      mode != :fails and owned ->
        name = short_name(config, owned)

        error!(
          config,
          :unsupported_ref,
          "#{fun} takes #{name} inside another value, but Elixir only lends it",
          at: fun,
          fix:
            "write `bloodier.Ref<#{name}>` there and read it with `r.with { v => .. }`, or `bloodier.RefMut<#{name}>` and `r.with { mut v => .. }` if any function changes a #{name}"
        )

      true ->
        :ok
    end
  end

  # What a function from Elixir can take and return.
  defp callback!(config, fun, params, ret, opts) do
    callbacks = for %{type: {:fn, _, _}} = p <- params, do: p
    fail = &error!(config, :unsupported_callback, &1, at: fun, fix: &2)

    for %{name: name, type: {:fn, _, result}} <- callbacks do
      if match?({:slice, _}, result),
        do:
          fail.("`#{name}` returns a borrowed slice, but nothing would own it", "return a `Vec`")

      if match?({:handle, _, _}, result) or match?({:ref, _}, result),
        do:
          fail.(
            "`#{name}` returns a reference, which Elixir may drop while #{fun} uses it",
            "pass the references as an argument"
          )
    end

    if match?({:fn, _, _}, ret),
      do: fail.("#{fun} returns a function", "return a value")

    if callbacks != [] and opts[:schedule],
      do:
        fail.(
          "`schedule:` is set for #{fun}, which takes a function and so runs on a thread of its own",
          "drop `schedule:`"
        )
  end

  # The function from Elixir could use the same value, and then both would wait forever.
  defp waits!(config, f, refs, decls) do
    if Enum.any?(f.params, &match?({:fn, _, _}, &1.type)) do
      locked =
        Enum.find_value(f.params, fn p ->
          Type.find(p.type, decls, fn
            {:ref, name} -> if Codegen.locked?(refs, name), do: name
            {:handle, "RefMut", {:ref, name}} -> name
            _ -> nil
          end)
        end)

      if locked do
        name = short_name(config, locked)

        error!(
          config,
          :unsupported_callback,
          "#{f.short} could call a function while it holds a lock on a #{name}, and would wait forever if that function used the same #{name}",
          at: f.short,
          fix:
            "use two calls: one that reads what the function needs, and one that stores what it returned"
        )
      end
    end
  end

  # How a function uses the state of its process: `:start` makes it, `:read` and `:write`
  # take it first, and `nil` does without. Elixir never sees it.
  defp state!(%{refs: [state]} = config, f, fns, decls) do
    name = short_name(config, state)
    fail = &error!(config, :unsupported_state, &1, at: &2, fix: &3)
    holds? = &(Type.find(&1, decls, fn t -> t == {:ref, state} || nil end) == true)

    case Enum.filter(fns, &(&1.ret == {:ref, state})) do
      [_] ->
        :ok

      [] ->
        fail.(
          "no `pub fn` returns a #{name}, so nothing makes the state",
          {:type, name},
          "write `pub fn start() -> #{name}`, with any parameters it needs"
        )

      [_, second | _] ->
        fail.(
          "#{second.short} returns a #{name} too, but one function has to make the state",
          second.short,
          "drop `pub` from all but one of them"
        )
    end

    {first, rest} = Enum.split(f.params, 1)

    case {f.ret, first} do
      {{:ref, ^state}, _} ->
        if Enum.any?(f.params, &(holds?.(&1.type) or match?({:fn, _, _}, &1.type))),
          do:
            fail.(
              "#{f.short} makes the state, so it cannot take a #{name} or a function",
              f.short,
              "take plain values, which are given where the module is started"
            )

        :start

      {ret, first} ->
        if holds?.(ret) or Enum.any?(rest, &holds?.(&1.type)) or
             Enum.any?(first, &(&1.type != {:ref, state} and holds?.(&1.type))),
           do:
             fail.(
               "#{f.short} uses a #{name}, which is the state, as an ordinary value",
               f.short,
               "take it once, as the first parameter, and return what Elixir needs from it"
             )

        case first do
          [%{type: {:ref, ^state}, mode: :mut}] -> :write
          [%{type: {:ref, ^state}}] -> :read
          _ -> nil
        end
    end
  end

  # A value that some function changes sits behind a lock, and only `RefMut` takes locks.
  defp handles!(config, f, refs, decls) do
    for t <- [f.ret | Enum.map(f.params, & &1.type)],
        name =
          Type.find(t, decls, fn
            {:handle, "Ref", {:ref, name}} -> name
            _ -> nil
          end),
        Codegen.locked?(refs, name) do
      name = short_name(config, name)

      error!(
        config,
        :unsupported_ref,
        "#{f.short} uses `bloodier.Ref<#{name}>`, but another function here changes a #{name}",
        at: f.short,
        fix: "write `bloodier.RefMut<#{name}>` and `r.with { mut v => .. }`, which waits its turn"
      )
    end
  end

  # Only a borrow can point into C's buffer, so an owned `Vec` is always one more copy.
  defp advise(config, fun, %{mode: :view, name: name, type: {:vec, t}})
       when is_numeric(t) do
    %{file: file, line: line} = Diagnostic.new(config, :advice, "", at: fun)

    IO.warn(
      "`#{name}: Vec<#{Type.render(t)}>` copies the argument. Take `#{name}: [#{Type.render(t)}]` to read it in place, or `move #{name}: Vec<#{Type.render(t)}>` if #{fun} has to own it",
      file: file,
      line: line
    )
  end

  defp advise(_, _, _), do: :ok

  defp edited(config, fun, f, params) do
    case Enum.filter(params, &Type.edited?/1) do
      [] ->
        f

      [%{type: {:slice, t}}] when f.ret == :unit and is_numeric(t) ->
        f

      _ ->
        error!(
          config,
          :unsupported_mut,
          "`mut` works on one parameter, a slice of numbers, in a function without a return type",
          at: fun,
          fix:
            "write it as `pub fn #{fun}(mut data: [u8])`: Elixir gets the edited copy back. Otherwise return a new value"
        )
    end
  end

  defp service!(config, fun, name) do
    full = if String.contains?(name, "."), do: name, else: "std.sys.#{name}"

    case Enum.find(@services, fn {_, s} -> s == full end) || extern(config, name) do
      {:extern, service} ->
        service

      nil ->
        error!(config, :not_allowed, "#{fun} needs #{name}, which Bloodier cannot provide",
          at: fun,
          fix: "use one of: #{@services |> Map.values() |> Enum.sort() |> Enum.join(", ")}"
        )

      {cap, _} ->
        if cap in config.allow,
          do: full,
          else:
            error!(
              config,
              :not_allowed,
              "#{fun} needs #{full}, but this module does not allow it",
              at: fun,
              fix: "add `allow: [#{inspect(cap)}]` to `use Bloodier` if that is intended"
            )
    end
  end
end
