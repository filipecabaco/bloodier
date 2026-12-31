defmodule Bloodier.Codegen.Blood do
  @moduledoc false
  # The functions between Erlang and the user's, for each `pub fn` number N:
  #
  #   * `run_N` is the user's function, under a name of its own that can carry a budget.
  #   * `call_N` takes the arguments as they crossed, calls `run_N` and makes the result.
  #   * `nif_N` is what Erlang calls. It reads numbers and binaries, which cannot trap, and calls
  #     `go_N`, where a trap ends.
  #   * `terms_N` is for where no NIF is: behind a port, and on a thread that calls back.

  import Bloodier.Type, only: [is_scalar: 1, is_numeric: 1, is_list_kind: 1]
  import Bloodier.Codegen, only: [ref_id: 1, locked?: 2, calls?: 1, waits?: 2]
  import Bloodier.Codegen.Terms, only: [move: 2]

  alias Bloodier.Codegen.Terms
  alias Bloodier.Type

  @byte {:int, "u8"}
  @bytes [{:slice, @byte}, {:vec, @byte}]

  # -- one function ---------------------------------------------------------

  @doc "All of the above for `f`, and `hs` with the helpers it needs."
  def function({f, i}, hs, ctx) do
    edited = Enum.find_index(f.params, &Type.edited?/1)

    {params, hs} =
      f.params
      |> Enum.with_index()
      |> Enum.map_reduce(hs, fn {p, n}, hs -> param(p, n, hs, Map.put(ctx, :fun, i)) end)

    # Shares are taken last, once nothing else can refuse the call and leave one behind.
    {shares, others} =
      f.params |> Enum.zip(params) |> Enum.split_with(&match?({%{type: {:ref, _}}, _}, &1))

    typed? = typed?(f)
    out = if typed?, do: Type.render(f.ret), else: "u64"
    ctx = Map.merge(ctx, %{fun: i, out: out, waits?: waits?(f, ctx.refs)})
    run = "run_#{i}(#{Enum.map_join(params, ", ", & &1.arg)})"
    {result, hs} = result(f, edited, hs, ctx)
    {finish, hs} = finish(f, run, result, typed?, hs, ctx)

    returned = if edited, do: Enum.at(f.params, edited).type, else: f.ret
    flagged? = not typed? and Enum.any?([returned | f.fails], &float?(&1, ctx.decls))
    crossing = Enum.filter(params, & &1.wire)

    call = %{
      f: f,
      i: i,
      out: out,
      typed?: typed?,
      waits?: ctx.waits?,
      many?: many_locks?(f, ctx),
      wires: [
        if(ctx.waits?, do: ", wait: bool", else: ""),
        Enum.map(crossing, &", #{&1.mode}a#{&1.n}: #{&1.wire}")
      ],
      pass: [
        if(ctx.waits?, do: ", wait", else: ""),
        Enum.map(crossing, &", #{&1.mode}a#{&1.n}#{&1.also}")
      ],
      params: params
    }

    inner = if flagged?, do: "plain_#{i}", else: "call_#{i}"

    text = """
    #{run(f, i)}
    fn #{inner}(env: u64, k: Atoms#{call.wires}) -> #{out}#{row("needs", ctx.host ++ f.needs)} {
    #{Enum.map(others, fn {_, p} -> p.decode end)}#{shares(shares, ctx)}#{twice(shares, ctx)}#{within_shares(shares, finish, ctx)}}
    #{if flagged?, do: checked_call(call, ctx)}
    #{if ctx.port? or calls?(f), do: terms(call, ctx)}
    #{if not ctx.port?, do: nif(call, ctx)}
    """

    {text, hs}
  end

  # Numbers that Erlang and Blood both have cross as they are, if nothing else can go wrong
  # between `nif_N` and the user's function.
  defp typed?(f),
    do:
      f.fails == [] and number?(f.ret) and
        Enum.all?(f.params, &(plain?(&1.type) and &1.mode != :mut))

  defp plain?(t), do: number?(t) or t in @bytes
  defp number?(t), do: is_scalar(t) and t != :bool

  defp run(f, i) do
    numbered = Enum.with_index(f.params)
    budget = if f.max_steps, do: "@budget(max_steps: #{f.max_steps})\n", else: ""

    params =
      Enum.map_join(numbered, ", ", fn {p, n} -> "#{mode(p)}x#{n}: #{Type.param(p.type)}" end)

    args = Enum.map_join(numbered, ", ", fn {p, n} -> "#{mode(p)}x#{n}" end)
    rows = row("needs", f.needs) <> row("fails", for({:named, name} <- f.fails, do: name))
    try = if f.fails == [], do: "", else: "?"

    "#{budget}fn run_#{i}(#{params}) -> #{Type.render(f.ret)}#{rows} { #{f.name}(#{args})#{try} }"
  end

  # Whether a value of this type can hold a float, so may be one Erlang refuses.
  defp float?(t, decls), do: Type.find(t, decls, &(&1 in [:f32, :f64] or nil)) == true

  defp checked_call(%{i: i} = call, ctx) do
    """
    fn call_#{i}(env: u64, k: Atoms#{call.wires}) -> u64#{row("needs", ctx.host ++ call.f.needs)} {
        let r = plain_#{i}(env, k#{call.pass})
        if noted(env, k) == UNUSABLE { unusable(env, k, #{i}) } else { r }
    }
    """
  end

  # What a function gives back: a changed argument, or what it returned.
  defp result(f, nil, hs, ctx) do
    {e, hs} = Terms.encoder(f.ret, hs, ctx)
    {if(f.ret == :unit, do: nil, else: "#{e}(env, k, #{move(f.ret, ctx)}r)"), hs}
  end

  # The NIF made the binary, and passes its term.
  defp result(f, n, hs, _) do
    case Enum.at(f.params, n).type do
      {:slice, @byte} ->
        {"if t#{n} != 0 { t#{n} } else { bytes_term(env, a#{n}) }", hs}

      {:slice, t} ->
        {name, hs} = Terms.numbers(:list, t, hs)
        {"#{name}(env, k, x#{n})", hs}
    end
  end

  # Calls `run` and turns what comes back into the result.
  defp finish(f, run, result, typed?, hs, ctx) do
    {arms, hs} = Enum.flat_map_reduce(f.fails, hs, &Terms.fail_arms(&1, &2, ctx))
    bind = if f.ret == :unit, do: "", else: "let r = "

    {cond do
       typed? -> "    #{run}\n"
       f.fails == [] -> "    #{bind}#{run}\n    #{result || "k.a_ok"}\n"
       result == nil -> try_block("#{run}?\n        k.a_ok", arms)
       true -> try_block("#{bind}#{run}?\n        pair(env, k.a_ok, #{result})", arms)
     end, hs}
  end

  defp try_block(body, arms), do: "    try {\n        #{body}\n    } catch {\n#{arms}    }\n"

  # -- parameters -----------------------------------------------------------

  # How each one crosses, and what turns it into the declared type.
  defp param(%{type: t} = p, n, hs, _) when is_scalar(t) and t != :bool,
    do: {given(p, n, Type.render(t)), hs}

  defp param(%{type: {:slice, @byte}, mode: :mut} = p, n, hs, _),
    do: {%{given(p, n, "[u8], t#{n}: u64") | mode: "mut ", also: ", t#{n}"}, hs}

  defp param(%{type: {:slice, @byte}} = p, n, hs, _), do: {given(p, n, "[u8]"), hs}

  defp param(%{type: {:vec, @byte}} = p, n, hs, _),
    do: {made(p, n, "[u8]", "    let x#{n} = a#{n}.to_vec()\n"), hs}

  defp param(%{type: {k, t}} = p, n, hs, ctx) when is_list_kind(k) and is_numeric(t) do
    {name, hs} = Terms.numbers(:nums, t, hs)
    {made(p, n, "u64", checked("x#{n}", n, "#{name}(env, a#{n})", ctx)), hs}
  end

  # The strings stay in one text and Blood gets views of it.
  defp param(%{type: {:slice, :view_str}} = p, n, hs, ctx) do
    decode =
      checked("(b#{n}, e#{n})", n, "get_texts(env, a#{n})", ctx) <>
        "    let x#{n} = views(b#{n}, e#{n})\n"

    {made(p, n, "u64", decode), hs}
  end

  defp param(%{type: {:ref, _}} = p, n, hs, _), do: {made(p, n, "u64", ""), hs}

  # A function stays in Elixir. Blood gets a closure that calls it.
  defp param(%{type: {:fn, args, _} = t} = p, n, hs, ctx) do
    {name, hs} = Terms.callback(t, hs, ctx)
    names = for i <- 0..(length(args) - 1)//1, do: "c#{i}"
    binds = Enum.zip_with(args, names, fn {mode, _}, c -> Type.mode(mode) <> c end)
    call = "#{name}(#{Enum.join(["env", "k", n | names], ", ")})"
    {%{given(p, n, nil) | arg: "|#{Enum.join(binds, ", ")}| { #{call} }"}, hs}
  end

  # In the memory of the caller until the end of the call, so only its text is checked.
  defp param(%{type: :str} = p, n, hs, ctx) do
    decode =
      checked(
        "x#{n}",
        n,
        "std.text.from_utf8_slice(a#{n})",
        ctx,
        "std.Malformed",
        "bytes_term(env, a#{n})"
      )

    {made(p, n, "[u8]", decode), hs}
  end

  defp param(p, n, hs, ctx) do
    {name, hs} = Terms.decoder(p.type, hs, ctx)
    {made(p, n, "u64", checked("x#{n}", n, "#{name}(env, k, a#{n})", ctx)), hs}
  end

  # An argument is used as it came, or `decode` first makes `x` of it.
  defp given(p, n, wire),
    do: %{n: n, type: p.type, wire: wire, mode: "", also: "", decode: "", arg: "#{mode(p)}a#{n}"}

  defp made(p, n, wire, decode),
    do: %{given(p, n, wire) | decode: decode, arg: "#{mode(p)}x#{n}"}

  defp checked(name, n, expr, ctx, error \\ "BadTerm", value \\ nil) do
    """
        let #{name} = #{expr} catch { #{error} { .. } => return #{wrong(n, value || "a#{n}", ctx)} }
    """
  end

  defp wrong(n, value, ctx), do: "wrong(env, k, #{ctx.fun}, #{n}, false, shown(env, k, #{value}))"

  # -- references -----------------------------------------------------------

  defp shares(shares, ctx) do
    for {{%{type: {:ref, name}}, %{n: n}}, i} <- Enum.with_index(shares) do
      undo =
        for {before, %{n: m}} <- Enum.take(shares, i),
            do: "        #{release(before.type, ctx)}(move s#{m})\n"

      """
          let (s_#{n}, k_#{n}): (u64, u64) = (0, 0)
          let found_#{n}: Option<std.sync.Shared<#{kept(name, ctx)}>> = if ref_get_#{ref_id(name)}(env, k, a#{n}, mut s_#{n}, mut k_#{n}) { move ref_share_#{ref_id(name)}(s_#{n}, k_#{n}) } else { .None }
          let .Some(s#{n}) = move found_#{n} else {
      #{undo}        return #{wrong(n, "a#{n}", ctx)}
          }
      """
    end
  end

  # A call that asked for the same lock twice would wait for itself.
  defp twice(shares, ctx) do
    locked =
      for {%{type: {:ref, name}}, %{n: n}} <- shares, locked?(ctx.refs, name), do: {name, n}

    for {{name, a}, i} <- Enum.with_index(locked), {^name, b} <- Enum.drop(locked, i + 1) do
      undo =
        for {p, %{n: m}} <- shares, do: "        #{release(p.type, ctx)}(move s#{m})\n"

      """
          if s_#{a} == s_#{b} && k_#{a} == k_#{b} {
      #{undo}        return #{wrong(b, "a#{b}", ctx)}
          }
      """
    end
  end

  # Two calls that each hold one lock and want the other's would wait forever, so calls that need
  # several go one at a time.
  defp many_locks?(f, ctx) do
    own =
      Enum.count(f.params, &(match?({:ref, _}, &1.type) and locked?(ctx.refs, elem(&1.type, 1))))

    handle? = fn t -> match?({:handle, "RefMut", _}, t) end
    inside = Enum.count(f.params, &Type.find(&1.type, ctx.decls, handle?))
    not ctx.port? and own + 2 * inside > 1
  end

  defp release({:ref, name}, ctx), do: release(locked?(ctx.refs, name))
  defp release(true), do: "std.sync.Shared.release_mutex"
  defp release(false), do: "bloodier.glue_release"

  # A closure cannot give up what it captured, so the shares go back after all of them.
  defp within_shares([], body, _), do: body

  defp within_shares([{_, %{n: n}} | _] = shares, body, ctx) do
    [
      nest(shares, body, ctx),
      for({p, %{n: n}} <- shares, do: "    #{release(p.type, ctx)}(move s#{n})\n"),
      "    out#{n}\n"
    ]
  end

  defp nest([], body, _), do: body

  defp nest([{%{type: {:ref, name}}, %{n: n}} | rest], body, ctx) do
    inside = [
      nest(rest, body, ctx),
      for({_, %{n: next}} <- Enum.take(rest, 1), do: "    out#{next}\n")
    ]

    if locked?(ctx.refs, name) do
      """
          let out#{n} = bloodier.glue_hold<#{name}, #{ctx.out}>(s#{n}, wait, |mut x#{n}| {
      #{inside}    }) ?? AGAIN
      """
    else
      """
          let out#{n} = std.sync.Shared.with(s#{n}, |o#{n}| std.sync.Shared.with(o#{n}, |x#{n}| {
      #{inside}    }))
      """
    end
  end

  defp kept(name, ctx),
    do:
      if(locked?(ctx.refs, name), do: "std.sync.Mutex<#{name}>", else: "std.sync.Shared<#{name}>")

  # Erlang holds a place in a store, and the store holds one share of the value. A call
  # takes a share of its own, so calls that only read do not wait for each other to end.
  # Threads that read one value often get a place each. A type that some function changes
  # sits behind a lock.
  @doc "What moves the values of one kept type in and out of its stores."
  def ref(%{name: name, id: id} = ref, at, ctx) do
    kept = kept(name, ctx)
    host = row("needs", ctx.host)

    new =
      if ref.mut?,
        do: "std.sync.Shared.new_mutex<#{name}>(move v)",
        else: "std.sync.Shared.new(std.sync.Shared.new<#{name}>(move v))"

    # Only values that never change can be in several places.
    spread =
      if ref.mut?,
        do: "{ shard, key, to => 0 }",
        else: "{ shard, key, to => bloodier.glue_spread<#{name}>(shard, key, to) }"

    get =
      cond do
        ctx.port? ->
          "state_get(k, mut shard, mut key)"

        ref.mut? ->
          "held_get(env, k, t, #{at}, k.shards_#{at}, mut shard, mut key, false, #{spread})"

        true ->
          "held_get(env, k, t, #{at}, k.shards_#{at}, mut shard, mut key, true, #{spread})"
      end

    make =
      if ctx.port? do
        """
            let shard = bloodier.glue_shard<#{kept}>(BOX_#{id})
            state_set(k, shard, bloodier.glue_keep<#{kept}>(shard, move s, BOX_#{id}))
            k.a_ok
        """
      else
        """
            let home = my_shard(k)
            let shard = k.shards_#{at}[home]
            let key = bloodier.glue_keep<#{kept}>(shard, move s, BOX_#{id})
            held_make(env, k, Held { maker: k.me, drop: Glue.at_drop().raw(), kind: #{at}, home, shard, key })
        """
      end

    """
    const BOX_#{id}: std.hot.BoxKey<std.SlotMap<std.sync.Shared<#{kept}>>> = bloodier.box_key<#{kept}>()
    fn ref_new_#{id}(env: u64, k: Atoms, move v: #{name}) -> u64#{host} { ref_add_#{id}(env, k, #{new}) }
    fn ref_add_#{id}(env: u64, k: Atoms, move s: std.sync.Shared<#{kept}>) -> u64#{host} {
    #{make}}
    fn ref_get_#{id}(env: u64, k: Atoms, t: u64, mut shard: u64, mut key: u64) -> bool#{host} { #{get} }
    fn ref_share_#{id}(shard: u64, key: u64) -> Option<std.sync.Shared<#{kept}>> { bloodier.glue_share<#{kept}>(shard, key, BOX_#{id}) }
    fn ref_drop_#{id}(shard: u64, key: u64) {
        if move bloodier.glue_take<#{kept}>(shard, key, BOX_#{id}) is .Some(s) { #{release(ref.mut?)}(move s) }
    }
    """
  end

  # -- without a NIF --------------------------------------------------------

  defp terms(%{i: i, f: f} = call, ctx) do
    reads =
      for %{wire: wire, n: n, type: t} = p <- call.params, wire != nil do
        no = "return #{wrong(n, "argv[#{n}]", %{ctx | fun: i})}"

        cond do
          number?(t) ->
            read_number(t, "argv[#{n}]", "a#{n}", no)

          t == :str or t in @bytes ->
            term = if p.also != "", do: "    let t#{n}: u64 = 0\n"

            "    let a#{n} = get_bytes(env, argv[#{n}]) catch { BadTerm { .. } => #{no} }\n#{term}"

          true ->
            "    let a#{n} = argv[#{n}]\n"
        end
      end

    wait = if call.waits?, do: "    let wait = true\n", else: ""

    """
    fn terms_#{i}(env: u64, k: Atoms, argv: [u64]) -> u64#{row("needs", ctx.host ++ f.needs)} {
    #{wait}#{reads}    let r = call_#{i}(env, k#{call.pass})
        #{made_term(call, "unusable(env, k, #{i})")}
    }
    """
  end

  defp made_term(%{typed?: false}, _), do: "r"

  defp made_term(%{f: %{ret: t}}, _) when is_scalar(t) and t not in [:f32, :f64],
    do: Terms.make(t, "r")

  defp made_term(%{f: %{ret: t}}, bad) do
    wide = if t == :f32, do: "r.to_f64()", else: "r"
    "if r.is_finite() { Env.make_double(env, #{wide}) } else { #{bad} }"
  end

  defp read_number(t, from, to, no) do
    {get, wide} = Terms.get(t, from)
    zero = Terms.zero(wide)

    "    let w_#{to}: #{wide} = #{zero}\n    if !#{get}, mut w_#{to}) { #{no} }\n    let #{to} = w_#{to}#{Terms.narrow(t)}\n"
  end

  # -- a NIF ----------------------------------------------------------------

  defp nif(%{f: f} = call, ctx) do
    if calls?(f), do: start_nif(call, ctx), else: direct_nif(call, ctx)
  end

  # Arguments come as a pointer to so many terms, which is what a struct of them is.
  defp argv(0), do: "u64"
  defp argv(n), do: "Args#{n}"

  defp direct_nif(%{i: i, f: f} = call, ctx) do
    p = ctx.prefix
    atoms = "Env.atoms(env)"

    reads =
      for %{wire: wire, n: n, type: t} <- call.params, wire != nil do
        no = "return Glue.wrong(env, #{atoms}, #{i}, #{n}, argv.a#{n})"

        cond do
          number?(t) ->
            read_number(t, "argv.a#{n}", "a#{n}", no)

          t == :str or t in @bytes ->
            "    let b#{n} = no_binary()\n    if Env.inspect(env, argv.a#{n}, mut b#{n}) == 0 { #{no} }\n"

          true ->
            ""
        end
      end

    edits = for {p, n} <- Enum.with_index(f.params), do: edit(p, n)

    {slow_from, slow_to} =
      if ctx.slow? and f.schedule not in [:dirty_cpu, :dirty_io],
        do:
          {"    let began = Env.now(2)\n",
           "    let us = Env.now(2).wrapping_sub(began)\n    if us >= 1000 { let _ = Glue.took(Env.atoms(env), #{i}, us) }\n"},
        else: {"", ""}

    pass =
      for %{wire: wire, n: n, type: t} <- call.params, wire != nil do
        cond do
          number?(t) -> ", a#{n}"
          wire =~ "t#{n}:" -> ", p#{n}, b#{n}.size, t#{n}"
          t == :str or t in @bytes -> ", b#{n}.data, b#{n}.size"
          true -> ", argv.a#{n}"
        end
      end

    wait = if call.waits?, do: "    let wait = Env.thread_kind() != 1\n", else: ""
    wait_pass = if call.waits?, do: ", if wait { 1 } else { 0 }", else: ""

    {lock, unlock} =
      cond do
        not call.many? ->
          {"", ""}

        call.waits? ->
          {"    if Glue.many(#{atoms}, if wait { 1 } else { 2 }) != 0 { return #{again(call)} }\n",
           "    let _ = Glue.many(#{atoms}, 0)\n"}

        true ->
          {"    let _ = Glue.many(#{atoms}, 1)\n", "    let _ = Glue.many(#{atoms}, 0)\n"}
      end

    needs = row("needs", ["Env", "Glue"])
    first = if call.typed?, do: "", else: "env, #{atoms}"
    given = IO.iodata_to_binary([wait_pass, pass])
    given = if call.typed?, do: String.trim_leading(given, ", "), else: given
    trap = if call.typed?, do: "r == #{Terms.zero(call.out)}", else: "r == 0"
    retry = if call.waits?, do: "    if r == AGAIN { return #{again(call)} }\n", else: ""

    outer = """
    @c_fn("#{p}_nif_#{i}", signal_safe: true) pub fn nif_#{i}(env: u64, argc: i32, argv: #{argv(length(f.params))}) -> u64#{needs} {
    #{wait}#{reads}#{large(call)}#{edits}#{lock}#{slow_from}    let r = Glue.go_#{i}(#{first}#{given})
        let code = if #{trap} { Glue.trap_code() } else { 0 }
    #{if call.many?, do: "    let error = if code != 0 { stopped(env, #{i}, code) } else { 0 }\n"}#{unlock}    if code != 0 { return #{if call.many?, do: "error", else: "stopped(env, #{i}, code)"} }
    #{retry}#{slow_to}    #{made_term(call, "Glue.unusable(env, #{atoms}, #{i})")}
    }
    """

    outer <> go(call, ctx)
  end

  # With `{:dirty_cpu, above: size}` only calls with a large argument pay for the way to another
  # scheduler, which costs more than most small calls. Nothing here may trap, so sizes are not added up.
  defp large(%{f: %{schedule: {:dirty_cpu, above: size}} = f} = call) do
    sized =
      for {%{type: t}, n} <- Enum.with_index(f.params), Type.sized?(t) do
        cond do
          t == :str or t in @bytes ->
            {"", "b#{n}.size > #{size}"}

          match?({:map, _, _}, t) ->
            {"    let size_#{n}: u64 = 0\n",
             "Env.get_map_size(env, argv.a#{n}, mut size_#{n}) != 0 && size_#{n} > #{size}"}

          true ->
            {"    let size_#{n}: u32 = 0\n",
             "Env.get_list_length(env, argv.a#{n}, mut size_#{n}) != 0 && size_#{n}.to_u64() > #{size}"}
        end
      end

    large = Enum.map_join(sized, " || ", fn {_, test} -> "(#{test})" end)

    [
      Enum.map(sized, &elem(&1, 0)),
      "    if (#{large}) && Env.thread_kind() == 1 { return #{again(call)} }\n"
    ]
  end

  defp large(_), do: ""

  defp again(%{i: i, f: f}),
    do: "Glue.again_#{i}(env, c#{inspect(f.short)}, DIRTY_CPU, Glue.at_#{i}(), argc, argv)"

  # The function changes a copy in the place where Erlang keeps it, the cheapest way to return one.
  defp edit(%{mode: :mut, type: {:slice, @byte}}, n) do
    """
        let t#{n}: u64 = 0
        let p#{n} = Env.new_binary(env, b#{n}.size, mut t#{n})
        if b#{n}.size > 0 { let _ = Env.copy(p#{n}, b#{n}.data, b#{n}.size) }
    """
  end

  defp edit(_, _), do: ""

  defp go(%{i: i, f: f} = call, ctx) do
    # Only flat things cross, and a boolean is one that Blood checks.
    wires = call.wires |> IO.iodata_to_binary() |> String.replace("wait: bool", "wait: i32")
    pass = call.pass |> IO.iodata_to_binary() |> String.replace(", wait", ", wait != 0")
    {head, run} = {"env: u64, k: Atoms", "call_#{i}(env, k#{pass})"}

    # `call_N` of a typed function has no use for the first two, but takes them.
    {head, run} =
      if call.typed?,
        do:
          {String.trim_leading(wires, ", "),
           "run_#{i}(#{Enum.map_join(call.params, ", ", &typed_arg/1)})"},
        else: {head <> wires, run}

    needs = if call.typed?, do: [], else: ctx.host

    {row, body} =
      if f.needs == [],
        do: {row("needs", needs), run},
        else: {"", "provide { #{layers(needs, f.needs)} } { #{run} }"}

    "@export(\"#{ctx.prefix}_go_#{i}\") pub fn go_#{i}(#{head}) -> #{call.out}#{row} { #{body} }\n"
  end

  defp typed_arg(%{type: {:vec, _}, n: n}), do: "move a#{n}.to_vec()"
  defp typed_arg(%{n: n}), do: "a#{n}"

  # The NIF of a function that calls back only starts it. It takes a reference as well.
  defp start_nif(%{i: i, f: f}, ctx) do
    n = length(f.params) + 1

    """
    @c_fn("#{ctx.prefix}_nif_#{i}", signal_safe: true) pub fn nif_#{i}(env: u64, argc: i32, argv: Args#{n}) -> u64 needs { Env, Glue } {
        let r = Glue.start_#{i}(env, Env.atoms(env), #{i}, argv, #{n})
        if r != 0 { return r }
        let code = Glue.trap_code()
        if code != 0 { stopped(env, #{i}, code) } else { r }
    }
    """
  end

  defp layers(host, needs) do
    {tasks, needs} = Enum.split_with(needs, &(&1 == "std.tasks.Tasks"))
    {sys, extern} = Enum.split_with(needs, &String.starts_with?(&1, "std.sys."))

    Enum.join(
      host ++
        if(sys != [], do: ["std.sys.Host"], else: []) ++
        if(tasks != [], do: ["std.tasks.PoolTasks"], else: []) ++ extern,
      ", "
    )
  end

  def row(_, []), do: ""
  def row(key, names), do: " #{key} { #{Enum.join(names, ", ")} }"
  defp mode(%{mode: :mut}), do: "mut "
  defp mode(%{mode: :move, type: t}) when not is_scalar(t), do: "move "
  defp mode(_), do: ""

  # -- the whole file -------------------------------------------------------

  @doc "The whole source file, around `code`."
  def file(code, %{fns: fns} = parts, ctx) do
    numbered = Enum.with_index(fns)

    about =
      for {f, i} <- numbered, do: "        #{i} => (#{string(f.short)}, #{length(f.params)})\n"

    modules = Enum.with_index(parts.modules)
    refs = Enum.with_index(ctx.refs)
    calls? = Enum.any?(fns, &calls?/1)
    {from, to} = ctx.paths

    """
    namespace #{Bloodier.Codegen.glue_package()}

    const MODULE: str = #{string(parts.module)}
    // What traps say in place of the file they mean.
    const SOURCE: str = #{string(from)}
    const FILE: str = #{string(to)}
    // A result for "a lock is taken". No term looks like this.
    const AGAIN: u64 = 1

    /// The name and arity of a function.
    fn about(f: u32) -> (str, i64) {
        match f {
    #{about}        _ => ("?", 0)
        }
    }

    /// Atoms never move, so each is looked up once. And what else a call may need to find.
    @repr(C) @derive(Copy) pub struct Atoms {
        /// Names the library, and is first in every version.
        image: u64
        me: u64, task: u64, slow: u64
        a_true: u64, a_false: u64
    #{for a <- parts.atoms, do: "    a_#{a}: u64\n"}#{for {_, i} <- modules, do: "    m_#{i}: u64\n"}\
    #{if calls? and not ctx.port?, do: "    task_type: u64, pool: u64\n"}\
    #{if refs != [] and not ctx.port?, do: "    held_type: u64, many: u64, threads: u64, thread_key: i32\n    near: [u64; 64]\n" <> Enum.map_join(refs, fn {_, i} -> "    shards_#{i}: [u64; 64]\n" end)}\
    }
    #{if ctx.port?, do: "fn no_atoms() -> Atoms { Atoms { #{Enum.map_join(atom_fields(parts, modules), ", ", &"#{&1}: 0")} } }\n"}\
    fn atoms(env: u64) -> Atoms needs { Env } {
        Atoms {
            image: 0, me: 0, task: 0, slow: 0
            a_true: atom(env, "true"), a_false: atom(env, "false")
    #{for a <- parts.atoms, do: "        a_#{a}: atom(env, #{string(a)})\n"}#{for {m, i} <- modules, do: "        m_#{i}: atom(env, #{string(m)})\n"}\
    #{if calls? and not ctx.port?, do: "        task_type: 0, pool: 0\n"}\
    #{if refs != [] and not ctx.port?, do: "        held_type: 0, many: 0, threads: 0, thread_key: 0, near: [0; 64]\n" <> Enum.map_join(refs, fn {_, i} -> "        shards_#{i}: [0; 64]\n" end)}\
        }
    }

    #{if code =~ "never<", do: "fn never<T>() -> T {\n    assert false\n    never<T>()\n}\n"}
    #{code}
    #{if ctx.port?, do: dispatch(numbered, ctx), else: library(numbered, refs, calls?, ctx)}
    """
  end

  defp atom_fields(parts, modules) do
    ~w(image me task slow a_true a_false) ++
      Enum.map(parts.atoms, &"a_#{&1}") ++ Enum.map(modules, fn {_, i} -> "m_#{i}" end)
  end

  defp string(s),
    do:
      inspect(s, binaries: :as_strings, printable_limit: :infinity) |> String.replace("$", "\\$")

  defp dispatch(numbered, ctx) do
    p = ctx.prefix
    arms = for {_, i} <- numbered, do: "        #{i} => terms_#{i}(env, k, argv)\n"
    # A call that does not fit the module comes from nobody who could be told.
    arities = for {f, i} <- numbered, do: "        #{i} => #{length(f.params)}\n"
    needs = numbered |> Enum.flat_map(fn {f, _} -> f.needs end) |> Enum.uniq()

    """
    fn arity(f: u32) -> u64 {
        match f {
    #{arities}        _ => 256
        }
    }
    fn dispatch(env: u64, k: Atoms, f: u32, argv: [u64]) -> u64#{row("needs", ctx.host ++ needs)} {
        match f {
    #{arms}        _ => 0
        }
    }

    /// Finds the atoms, and answers how many names there are now.
    fn known(request: Terms, own: std.sync.Mutex<Own>, words: u64, mut k: Atoms) -> u64 needs { Sys } {
        provide { Env.Terms(request, own, words) } { k = atoms(0) }
        std.sync.Mutex.with(own) { mut o => o.names.ends.len() }
    }
    fn answer(request: Terms, own: std.sync.Mutex<Own>, words: u64, k: Atoms, f: u32, argv: [u64]) -> u64#{row("needs", ["Sys" | needs])} {
        provide { Env.Terms(request, own, words) } { dispatch(0, k, f, argv) }
    }
    fn serve(words: u64)#{row("needs", ["Sys" | needs])} {
        let own = std.sync.Mutex.new(no_own())
        let request = no_terms()
        let k = no_atoms()
        let names = known(request, own, words, mut k)
        let argv: Vec<u64> = []
        while true {
            let f = next(mut request, own, mut argv)
            if argv.len() != arity(f) { Sys.exit(BROKEN) }
            put_word(words, CALL, f.to_u64())
            put_word(words, NOTED, 0)
            reply(request, own, answer(request, own, words, k, f, argv), false, names)
        }
        let _ = std.sync.Mutex.into_inner(move own)
    }
    @export("#{p}_serve") pub fn serve_c(words: u64) -> i32 {
        provide { std.Unsafe, #{layers(["Sys"], needs)} } { serve(words) }
        1
    }
    @export("#{p}_failed") pub fn failed_c(words: u64, code: i32, at: u64, n: u64) -> i32 needs { Sys } {
        let own = std.sync.Mutex.new(no_own())
        let request = no_terms()
        let k = no_atoms()
        let names = known(request, own, words, mut k)
        let bytes = Vec.filled<u8>(n, 0)
        if n > 0 { let _ = Sys.copy_bytes(mut bytes, at, n) }
        Sys.free(at)
        let text = std.text.from_utf8_lossy(bytes)
        let error = provide { Env.Terms(request, own, words) } { trapped(0, k, word(words, CALL).to_u32(), code, text, Env.noted()) }
        reply(request, own, error, true, names)
        let _ = std.sync.Mutex.into_inner(move own)
        1
    }
    @export("#{p}_begin") pub fn begin_c(argc: i32, argv: u64) -> u64 needs { Sys } { begin(argc, argv) }
    @export("#{p}_ready") pub fn ready_c() -> i32 needs { Sys } {
        say(READY, "")
        1
    }
    shareable extern service Glue {
        fn trap_code() -> i32 = "blood_last_trap_code"
        fn trap_text() -> u64 = "blood_last_trap_msg"
        fn begin(argc: i32, argv: u64) -> u64 = "#{p}_begin"
        fn ready() -> i32 = "#{p}_ready"
        fn serve(words: u64) -> i32 = "#{p}_serve"
        fn failed(words: u64, code: i32, at: u64, n: u64) -> i32 = "#{p}_failed"
    }
    @export("#{p}_main") pub fn main_c(argc: i32, argv: u64) -> i32 needs { Sys, Glue } {
        let words = Glue.begin(argc, argv)
        if words == 0 || Glue.ready() == 0 { return 1 }
        while true {
            let _ = Glue.serve(words)
            // The next function with a frame clears the text, so it is copied first.
            let code = Glue.trap_code()
            let from = Glue.trap_text()
            let n = Sys.strlen(from)
            let text = Sys.malloc(n + 1)
            if text != 0 { let _ = Sys.copy(text, from, n) }
            if Glue.failed(words, code, text, if text == 0 { 0 } else { n }) == 0 { Sys.exit(BROKEN) }
        }
        0
    }
    """
  end

  # The table Erlang asks for when it loads the library, and what fills the atoms.
  defp library(numbered, refs, calls?, ctx) do
    p = ctx.prefix
    refs? = refs != []
    arities = for {f, _} <- numbered, do: length(f.params) + if(calls?(f), do: 1, else: 0)

    structs =
      for n <- arities |> Enum.uniq() |> Enum.reject(&(&1 == 0)),
          do:
            "@repr(C) @derive(Copy) pub struct Args#{n} { #{Enum.map_join(0..(n - 1), ", ", &"a#{&1}: u64")} }\n"

    funcs =
      for {f, _} <- numbered do
        {name, extra} =
          if calls?(f),
            do: {f.short |> Bloodier.Callback.start() |> Atom.to_string(), 1},
            else: {f.short, 0}

        flag = if extra == 1, do: 0, else: Map.get(%{dirty_cpu: 1, dirty_io: 2}, f.schedule, 0)
        {name, length(f.params) + extra, flag}
      end

    replies =
      if calls?, do: [{"__bloodier_reply__", 1, 0}, {"__bloodier_reply__", 2, 0}], else: []

    ats =
      for({_, i} <- numbered, do: "at_#{i}") ++
        if(calls?, do: ["at_reply_1", "at_reply_2"], else: [])

    rows =
      for {{{name, arity, flag}, at}, i} <- Enum.with_index(Enum.zip(funcs ++ replies, ats)),
          do:
            "        all.write_at(#{i}, Func { name: c#{inspect(name)}.as_ptr(), arity: #{arity}, run: Glue.#{at}(), flags: #{flag} })\n"

    count = length(ats)
    host = ctx.host

    """
    #{structs}
    shareable extern service Glue {
        fn trap_code() -> i32 = "blood_last_trap_code"
        fn trap_text() -> u64 = "blood_last_trap_msg"
    #{for {f, i} <- numbered, do: glue_ops(f, i, code_wires(ctx, i), p)}\
        fn wrong(env: u64, k: u64, f: u32, n: u32, value: u64) -> u64 = "#{p}_wrong"
        fn unusable(env: u64, k: u64, f: u32) -> u64 = "#{p}_unusable"
        fn trapped(env: u64, k: u64, f: u32, code: i32, text: u64, n: u64) -> u64 = "#{p}_trapped"
        fn took(k: u64, f: u32, us: i64) -> i32 = "#{p}_took"
        @c_symbol("#{p}_load") fn at_load() -> std.ffi.CFn<u64>;
        @c_symbol("#{p}_upgrade") fn at_upgrade() -> std.ffi.CFn<u64>;
    #{if refs?, do: "    fn many(k: u64, how: i32) -> i32 = \"#{p}_many\"\n    fn dtor(env: u64, obj: u64) -> i32 = \"#{p}_dtor\"\n    @c_symbol(\"#{p}_dtor_c\") fn at_dtor() -> std.ffi.CFn<u64>;\n    @c_symbol(\"#{p}_drop\") fn at_drop() -> std.ffi.CFn<u64>;\n"}\
    #{if calls?, do: task_ops(p)}\
    }

    fn stopped(env: u64, f: u32, code: i32) -> u64 needs { Env, Glue } {
        // The next function with a frame clears the text, so it is copied first.
        let from = Glue.trap_text()
        let n = Env.strlen(from)
        let text = Env.malloc(n + 1)
        if text != 0 { let _ = Env.copy(text, from, n) }
        Glue.trapped(env, Env.atoms(env), f, code, text, if text == 0 { 0 } else { n })
    }
    @export("#{p}_wrong") pub fn wrong_c(env: u64, k: Atoms, f: u32, n: u32, value: u64) -> u64#{row("needs", host)} { wrong(env, k, f, n, false, value) }
    @export("#{p}_unusable") pub fn unusable_c(env: u64, k: Atoms, f: u32) -> u64#{row("needs", host)} { unusable(env, k, f) }
    @export("#{p}_trapped") pub fn trapped_c(env: u64, k: Atoms, f: u32, code: i32, text: u64, n: u64) -> u64#{row("needs", host)} {
        let t = Vec.filled<u8>(n, 0)
        if n > 0 { let _ = Env.copy_out(mut t, text, n) }
        Env.free(text)
        trapped(env, k, f, code, std.text.from_utf8_lossy(t), noted(env, k))
    }
    @export("#{p}_took") pub fn took_c(k: Atoms, f: u32, us: i64) -> i32#{row("needs", host)} {
        took(k, f, us)
        0
    }
    #{if refs?, do: ref_functions(refs, ctx)}
    #{if calls?, do: task_functions(numbered, ctx)}
      /// Erlang keeps what `data` points to for the module, and gives it to every call.
    fn open(env: u64, mut data: u64) -> i32#{row("needs", host)} {
        let k = atoms(env)
        k.image = Glue.at_load().raw()
        #{if ctx.slow?, do: "k.slow = std.hot.box_new_shared<Vec<u32>>(Vec.filled<u32>(#{max(length(numbered), 1)}, 0))"}
        k.me = Env.malloc(std.mem.size_of<Atoms>())
        if k.me == 0 || !ready(env, mut k) { return 1 }
        stay()
        data = k.me
        let _ = Env.keep(k.me, k, std.mem.size_of<Atoms>())
        0
    }
    fn ready(env: u64, mut k: Atoms) -> bool#{row("needs", host)} {
        #{if refs?, do: "if !refs_open(env, mut k) { return false }"}
    #{for {ref, at} <- refs, do: "    if k.shards_#{at}[0] == 0 { for i in 0..SHARDS { k.shards_#{at}[i] = bloodier.glue_shard<#{kept(ref.name, ctx)}>(BOX_#{ref.id}) } }\n"}\
        #{if calls?, do: "if !tasks_open(env, mut k) { return false }"}
        true
    }
    @export("#{p}_load") pub fn load(env: u64, mut data: u64, info: u64) -> i32#{row("needs", host)} { open(env, mut data) }
    /// The same library again keeps its references, and what they need.
    @export("#{p}_upgrade") pub fn upgrade(env: u64, mut data: u64, mut old: u64, info: u64) -> i32#{row("needs", host)} {
        if old == 0 || word(old) != Glue.at_load().raw() { return open(env, mut data) }
        let k = atoms(env)
        let _ = Env.load(mut k, old, std.mem.size_of<Atoms>())
        if !ready(env, mut k) { return 1 }
        data = old
        0
    }
    @export("nif_init") pub fn nif_init() -> u64 {
        provide { std.Unsafe, Env, Glue } {
            let funcs = Env.malloc(#{count} * std.mem.size_of<Func>())
            let entry = Env.malloc(std.mem.size_of<Entry>())
            if funcs == 0 || entry == 0 { return 0 }
            let all = std.ffi.MutPtr.from_raw<Func>(funcs)
    #{rows}        std.ffi.MutPtr.from_raw<Entry>(entry).write(Entry {
                major: 2, minor: 15, name: c#{inspect(ctx.module)}.as_ptr(), count: #{count}, funcs
                load: Glue.at_load(), reload: 0, upgrade: Glue.at_upgrade(), unload: 0
                vm: c"beam.vanilla".as_ptr(), options: 1, resource_init_size: 40, min_erts: c"erts-12.0".as_ptr()
            })
            entry
        }
    }
    """
  end

  defp code_wires(ctx, i), do: Map.fetch!(ctx.wires, i)

  defp glue_ops(f, i, wires, p) do
    if calls?(f) do
      """
          fn start_#{i}(env: u64, k: u64, f: u32, argv: Args#{length(f.params) + 1}, n: u64) -> u64 = "#{p}_start"
          @c_symbol("#{p}_nif_#{i}") fn at_#{i}() -> std.ffi.CFn<u64>;
      """
    else
      """
          fn go_#{i}#{wires} = "#{p}_go_#{i}"
          fn again_#{i}(env: u64, name: std.ffi.CStr, flags: i32, run: std.ffi.CFn<u64>, argc: i32, argv: #{argv(length(f.params))}) -> u64 = "enif_schedule_nif"
          @c_symbol("#{p}_nif_#{i}") fn at_#{i}() -> std.ffi.CFn<u64>;
      """
    end
  end

  @doc "How `nif_N` declares the `go_N` it calls: a slice is a pointer and a length."
  def wires({f, i}, ctx) do
    params =
      for {p, n} <- Enum.with_index(f.params), not match?({:fn, _, _}, p.type) do
        cond do
          number?(p.type) -> "a#{n}: #{Type.render(p.type)}"
          p.type == {:slice, @byte} and p.mode == :mut -> "a#{n}: u64, n#{n}: u64, t#{n}: u64"
          p.type == :str or p.type in @bytes -> "a#{n}: u64, n#{n}: u64"
          true -> "a#{n}: u64"
        end
      end

    typed? = typed?(f)

    head =
      if typed?,
        do: [],
        else: ["env: u64", "k: u64"] ++ if(waits?(f, ctx.refs), do: ["wait: i32"], else: [])

    {i,
     "(#{Enum.join(head ++ params, ", ")}) -> #{if typed?, do: Type.render(f.ret), else: "u64"}"}
  end

  defp ref_functions(refs, ctx) do
    p = ctx.prefix

    arms =
      for {%{id: id}, at} <- refs,
          do:
            "        #{at} => held_drop(k, obj, held, k.shards_#{at}, { shard, key => ref_drop_#{id}(shard, key) })\n"

    """
    /// Takes, gives back or tries to take what calls that lock several values hold.
    @c_fn("#{p}_many", signal_safe: true) pub fn many_c(k: Atoms, how: i32) -> i32 needs { Refs } {
        if how == 2 { return Refs.try_lock(k.many) }
        if how == 1 { Refs.lock(k.many) } else { Refs.unlock(k.many) }
        0
    }
    @c_fn("#{p}_dtor_c", signal_safe: true) pub fn dtor_c(env: u64, obj: u64) needs { Glue } { let _ = Glue.dtor(env, obj) }
    /// The library that is loaded now drops references of older ones too, and each knows how.
    extern service Maker { @indirect fn drop(run: u64, obj: u64) -> i32 }
    @export("#{p}_dtor") pub fn dtor(env: u64, obj: u64) -> i32 {
        provide { std.Unsafe, Maker, Refs } {
            let held = no_held()
            let _ = Refs.read(mut held, obj, std.mem.size_of<Held>())
            Maker.drop(held.drop, obj)
        }
    }
    @export("#{p}_drop") pub fn drop_c(obj: u64) -> i32 {
        provide { std.Unsafe, Refs } {
            let held = no_held()
            let _ = Refs.read(mut held, obj, std.mem.size_of<Held>())
            let k = std.ffi.Ptr.from_raw<Atoms>(held.maker).read()
            match held.kind {
        #{arms}            _ => { }
            }
        }
        0
    }
    """
  end

  defp task_ops(p) do
    """
        fn next(k: u64) -> u64 = "#{p}_next"
        fn run(k: u64, task: u64) -> u64 = "#{p}_run"
        fn run_trapped(k: u64, task: u64, code: i32, text: u64, n: u64) -> u64 = "#{p}_run_trapped"
        fn task_end(obj: u64) -> i32 = "#{p}_task_end"
        fn task_down(obj: u64) -> i32 = "#{p}_task_down"
        fn reply_1(env: u64, k: u64, argv: u64, n: u64) -> u64 = "#{p}_reply"
        @c_symbol("#{p}_worker") fn at_worker() -> std.ffi.CFn<u64>;
        @c_symbol("#{p}_task_dtor") fn at_task_dtor() -> std.ffi.CFn<u64>;
        @c_symbol("#{p}_task_down_c") fn at_task_down() -> std.ffi.CFn<u64>;
        @c_symbol("#{p}_reply_c") fn at_reply_1() -> std.ffi.CFn<u64>;
        @c_symbol("#{p}_reply_c") fn at_reply_2() -> std.ffi.CFn<u64>;
    """
  end

  defp task_functions(numbered, ctx) do
    p = ctx.prefix
    calling = for {f, i} <- numbered, calls?(f), do: {f, i}
    arms = for {_, i} <- calling, do: "                #{i} => terms_#{i}(t.out, own, argv)\n"
    needs = calling |> Enum.flat_map(fn {f, _} -> f.needs end) |> Enum.uniq()
    host = row("needs", ctx.host)

    {run_row, open, close} =
      if needs == [],
        do: {host, "{", "}"},
        else: {"", "provide { #{layers(ctx.host, needs)} } {", "}"}

    """
    @export("#{p}_start") pub fn start_c(env: u64, k: Atoms, f: u32, argv: [u64]) -> u64#{host} { task_start(env, k, f, argv) }
    @export("#{p}_reply") pub fn reply_c(env: u64, k: Atoms, argv: [u64]) -> u64#{host} { task_reply(env, k, argv) }
    @c_fn("#{p}_reply_c", signal_safe: true) pub fn reply_nif(env: u64, argc: i32, argv: u64) -> u64 needs { Env, Glue } {
        Glue.reply_1(env, Env.atoms(env), argv, if argc == 2 { 2 } else { 1 })
    }
    @export("#{p}_task_end") pub fn task_end_c(obj: u64) -> i32#{host} {
        task_end(task_at(obj))
        0
    }
    @export("#{p}_task_down") pub fn task_down(obj: u64) -> i32#{host} {
        tell(task_at(obj), .Gone)
        0
    }
    @c_fn("#{p}_task_dtor", signal_safe: true) pub fn task_dtor(env: u64, obj: u64) needs { Glue } { let _ = Glue.task_end(obj) }
    @c_fn("#{p}_task_down_c", signal_safe: true) pub fn task_down_c(env: u64, obj: u64, pid: u64, monitor: u64) needs { Glue } { let _ = Glue.task_down(obj) }

    @export("#{p}_next") pub fn next_c(k: Atoms) -> u64#{host} { next_task(k) }
    @export("#{p}_run") pub fn run_c(k: Atoms, at: u64) -> u64#{run_row} {
        #{open}
            let t = task_at(at)
            if !task_gone(t) {
                let own = task_atoms(k, at)
                let argv = get_list(t.given, t.args) catch { BadTerm { .. } => [] }
                let r = match t.index {
    #{arms}                _ => 0
                }
                task_answer(t, at, r)
            }
            Tasks.release(at)
        #{close}
        1
    }
    @export("#{p}_run_trapped") pub fn run_trapped(k: Atoms, at: u64, code: i32, text: u64, n: u64) -> u64#{host} {
        let bytes = Vec.filled<u8>(n, 0)
        if n > 0 { let _ = Env.copy_out(mut bytes, text, n) }
        Env.free(text)
        let t = task_at(at)
        let own = task_atoms(k, at)
        let r = trapped(t.out, own, t.index, code, std.text.from_utf8_lossy(bytes), noted(t.out, own))
        task_answer(t, at, r)
        Tasks.release(at)
        1
    }
    @c_fn("#{p}_worker", signal_safe: true) pub fn worker(k: u64) -> u64 needs { Env, Glue } {
        while true {
            let task = Glue.next(k)
            if task == 0 { return 0 }
            if Glue.run(k, task) == 0 {
                let code = Glue.trap_code()
                let from = Glue.trap_text()
                let n = Env.strlen(from)
                let text = Env.malloc(n + 1)
                if text != 0 { let _ = Env.copy(text, from, n) }
                let _ = Glue.run_trapped(k, task, code, text, if text == 0 { 0 } else { n })
            }
        }
        0
    }
    """
  end
end
