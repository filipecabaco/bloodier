defmodule Bloodier do
  @moduledoc """
  Write NIFs in [Blood](https://blood-lang.org), inline in your Elixir modules.

      defmodule MyApp.Native do
        use Bloodier, otp_app: :my_app

        ~B\"\"\"
        /// The mean of a list of numbers.
        pub fn mean(xs: [f64]) -> f64 {
            let total: f64 = 0.0
            for x in xs { total += x }
            total / xs.len().to_f64()
        }
        \"\"\"
      end

      MyApp.Native.mean([1.0, 3.0])
      #=> 2.0

  Every `pub fn` becomes a function of the module, with its docs and typespec.

  Take `[f64]` or `[u8]` to read a list of numbers or a binary without copying it in
  Blood. A `mut` slice in a function without a return type is edited and handed back:

      pub fn invert(mut data: [u8]) {
          for i in 0..data.len() { data[i] = data[i] ^ 255 }
      }

      MyApp.Native.invert(<<0, 255>>)
      #=> <<255, 0>>

  `usage-rules.md` collects what makes Blood code fast, and is written for coding agents.

  ## References

  List a type in `refs:` to keep its values in Blood between calls:

      use Bloodier, otp_app: :my_app, deps: ["regex"], refs: ["regex.Matcher", :Counter]

      pub fn compile(p: str) -> regex.Matcher fails { regex.Refused } {
          regex.Matcher.compile(p, regex.CompileOptions {})?
      }
      pub fn count(m: regex.Matcher, text: [u8]) -> u64 { regex.find_all_bytes(m, text).len() }

      pub struct Counter { n: i64 }
      pub fn counter() -> Counter { Counter { n: 0 } }
      pub fn add(mut c: Counter, by: i64) -> i64 {
          c.n += by
          c.n
      }

  The value is freed once no process holds the reference. Any number of processes can
  read it at once. If some function takes the type as `mut`, every call that uses it
  takes a lock and waits its turn, so keep those calls short. References work only on
  the node, and in the version of the module, that made them.

  Results can hold the type anywhere, as in `Vec<Counter>`, and Elixir gets a reference for each value.
  Arguments that hold references inside other values name them `bloodier.Ref<T>`, or
  `bloodier.RefMut<T>` if some function changes a `T`:

      pub fn total(cs: [bloodier.RefMut<Counter>]) -> i64 {
          let t: i64 = 0
          for c in cs { t += c.with { mut v => v.n } }
          t
      }

  A trap during such a call leaves the value in memory for good. If the call held locks,
  the values it had locked are lost: later calls with them trap as well, but never hang.
  A value that can change cannot be passed twice in one call.

  ## Calling Elixir from Blood

  A parameter with a function type takes an Elixir function:

      pub fn first_line(text: str, wanted: str -> bool) -> Option<str> {
          for line in text.split("\\n") { if wanted(line) { return .Some(line.clone()) } }
          .None
      }

      MyApp.Native.first_line("a\\nbc", &(byte_size(&1) > 1))
      #=> "bc"

  It runs in the process that made the call. If it raises, throws or exits, the Blood code stops and
  the caller sees that error. The Blood code runs on a thread of its own, so waiting for Elixir never
  holds up a scheduler. Such a function cannot also use a value that Blood keeps and can change.

  ## Other ways to run Blood

  `Bloodier.Port` runs a module in separate processes, where a crash cannot reach the VM.
  `Bloodier.Program` runs whole programs, in Blood or not.

  ## Options

    * `:otp_app` - required, the application whose `priv/native` holds the library.
    * `:crate` - a directory with a Blood package, instead of inline code.
    * `:allow` - what the Blood code may touch: any of `:fs`, `:net`, `:env`,
      `:clock`, `:random`, `:process`, `:stdio`, and `:threads` for parallel loops with
      `std.tasks`. Default `[]`. The build fails if a function needs anything else. A crate with
      C code also needs `:ffi`. In a NIF, C code can do anything. In a port the operating
      system holds it to this list too, see `Bloodier.Port`.
    * `:max_steps` - a step budget for every call. A call that exceeds it raises
      `Bloodier.TrapError` with reason `:step_budget_exceeded`.
    * `:nifs` - options per function: `[spin: [max_steps: 10_000, schedule: :dirty_cpu]]`.
      Functions that do I/O run on dirty I/O schedulers unless told otherwise. A dirty scheduler
      costs a small call more than its work, so if only large arguments are slow, write
      `schedule: {:dirty_cpu, above: 16_384}`. Calls then go there when a binary has more bytes
      than that, or a list or map more items.
    * `:structs` - `[Point: MyApp.Point]` returns that struct instead of a plain map.
    * `:refs` - `["regex.Matcher", :Table]` keeps values of these types in Blood. Elixir gets a
      reference to pass back. See "References" above.
    * `:deps` - official Blood packages for inline code, such as `["regex"]`.
    * `:port` - `true`, or a list of options, runs the code in processes of its own instead
      of inside the VM. See `Bloodier.Port`.
    * `:state` - with `:port`, the type of a value that each process makes when it starts, and
      keeps. See "State" in `Bloodier.Port`.
    * `:precompiled` - where prebuilt libraries come from: `:bundled`, or
      `[base_url: "https://...", format: :tar_gz]`. See `mix bloodier.package`.
  """

  alias Bloodier.{Artifacts, Callback, Compiler, Config, Toolchain}

  defmacro __using__(opts) do
    quote do
      @bloodier_opts unquote(opts)
      Module.register_attribute(__MODULE__, :bloodier_code, accumulate: true)
      import Bloodier, only: [sigil_B: 2]
      @before_compile Bloodier
    end
  end

  @doc "Adds Blood source to the current module. May be used several times."
  defmacro sigil_B({:<<>>, meta, [code]}, _modifiers) when is_binary(code) do
    # Heredoc content starts on the line after the opening quotes.
    line = if meta[:indentation], do: __CALLER__.line + 1, else: __CALLER__.line
    indent = meta[:indentation] || 0

    quote do
      @bloodier_code {unquote(line), unquote(code), unquote(indent)}
      :ok
    end
  end

  defmacro __before_compile__(env) do
    opts = Module.get_attribute(env.module, :bloodier_opts)
    config = Config.new(env, opts, Module.get_attribute(env.module, :bloodier_code))
    {functions, library, tools} = build(config)

    info =
      Map.merge(tools, %{functions: functions, library: library, config: config})

    file = library <> Artifacts.extension(config)

    quote do
      for path <- unquote(Config.external(config)), do: @external_resource(path)

      unquote_splicing(
        for text <- functions |> Enum.flat_map(& &1.types) |> Enum.uniq() do
          quote do: @type(unquote(Code.string_to_quoted!(text)))
        end
      )

      unquote_splicing(
        for {f, _} = numbered <- Enum.with_index(functions),
            f[:state] != :start,
            do: stub(numbered, config)
      )

      @doc false
      def __bloodier__, do: unquote(Macro.escape(info))

      @doc false
      # Mix asks this on every compile. A library can get lost, as with `git clean`.
      def __mix_recompile__?, do: Bloodier.Artifacts.lost?(__bloodier__().config, unquote(file))

      unquote_splicing(if config.port, do: [starter()], else: loader(config, library, functions))
    end
  end

  # -- what a module gets ---------------------------------------------------

  defp stub({f, index}, config) do
    name = String.to_atom(f.name)
    direct? = !config.port and f.callbacks == []
    args = for a <- f.args, do: Macro.var(:"#{if direct?, do: "_"}#{a}", __MODULE__)

    body =
      cond do
        direct? ->
          quote do: :erlang.nif_error(:nif_not_loaded)

        config.port ->
          quote do
            Bloodier.Port.call(
              __MODULE__,
              unquote(index),
              unquote(name),
              unquote(args),
              unquote(f.callbacks),
              unquote(f[:state] != nil)
            )
          end

        true ->
          quote do
            Bloodier.Callback.call(
              __MODULE__,
              unquote(name),
              unquote(args),
              unquote(f.callbacks)
            )
          end
      end

    quote do
      @doc unquote(f.doc)
      @spec unquote(Code.string_to_quoted!(f.spec))
      def unquote(name)(unquote_splicing(args)), do: unquote(body)
    end
  end

  defp starter do
    quote do
      @doc "Starts what runs this module's code. See `Bloodier.Port`."
      def child_spec(opts), do: Bloodier.Port.child_spec(__MODULE__, opts)
    end
  end

  defp loader(config, library, functions) do
    load =
      quote do
        @on_load :__bloodier_load__
        @doc false
        def __bloodier_load__ do
          unquote(config.dir || config.otp_app)
          |> Bloodier.Artifacts.native()
          |> :filename.join(unquote(String.to_charlist(library)))
          |> :erlang.load_nif(0)
        end
      end

    # The NIFs behind functions that call back into Elixir.
    starts =
      for %{callbacks: [_ | _]} = f <- functions, do: {Callback.start(f.name), length(f.args) + 1}

    replies = if starts == [], do: [], else: [__bloodier_reply__: 1, __bloodier_reply__: 2]

    hidden =
      for {name, arity} <- starts ++ replies do
        args = for _ <- 1..arity, do: quote(do: _)

        quote do
          @doc false
          def unquote(name)(unquote_splicing(args)), do: :erlang.nif_error(:nif_not_loaded)
        end
      end

    [load | hidden]
  end

  # -- building -------------------------------------------------------------

  defp build(config) do
    priv = Artifacts.dir!(config)

    case Artifacts.fetch(config, priv) do
      {:ok, functions, library, tools} -> {functions, library, tools}
      :build -> from_source(config, priv)
    end
  end

  # The name carries a hash because `dlopen` returns the image it already has for
  # a known path, which would keep old code running after a recompile.
  defp from_source(config, priv) do
    # Before anything else, so that a machine without support hears that and nothing else.
    target = Toolchain.target!()

    key =
      Config.key(
        {config.source_hash, Config.builders_hash(), config.source, Toolchain.blood_version(),
         Toolchain.cpu(config), target, Compiler.slow_calls?(config),
         :erlang.system_info(:version)}
      )

    tools = %{
      launcher: if(config.port, do: Compiler.launcher(priv, target))
    }

    library = "#{config.name}-#{key}"
    out = Path.join(priv, library <> Artifacts.extension(config))
    cache = Path.join(config.stage, "functions.term")

    with true <- File.exists?(out),
         {:ok, bin} <- File.read(cache),
         {^key, functions} <- :erlang.binary_to_term(bin) do
      Artifacts.replace(config, priv, out, nil)
      {functions, library, tools}
    else
      _ ->
        functions = __functions__(config)
        link = &Compiler.link(config, target, Artifacts.kind(config), &1)
        Artifacts.replace(config, priv, out, link)
        File.write!(cache, :erlang.term_to_binary({key, functions}))
        {functions, library, tools}
    end
  end

  @doc false
  # Prepares the build, and says what the module needs to know about each function.
  def __functions__(config) do
    for f <- Compiler.prepare(config) do
      # The state is not an argument, so Elixir hears nothing of it.
      f = if f[:state] in [:read, :write], do: hide_state(f), else: f

      %{
        name: f.short,
        args: Enum.map(f.params, & &1.name),
        params: Enum.zip_with(f.params, f.types, &%{name: &1.name, type: &2}),
        doc: f.doc,
        spec: f.spec,
        types: f.typedefs,
        schedule: f.schedule,
        callbacks:
          for({%{type: {:fn, args, _}}, at} <- Enum.with_index(f.params), do: {at, length(args)})
      }
      |> Map.merge(Map.take(f, [:atoms, :state]))
    end
  end

  defp hide_state(f) do
    [_ | params] = f.params
    [_ | types] = f.types
    {start, _} = :binary.match(f.spec, " :: ")
    result = binary_part(f.spec, start, byte_size(f.spec) - start)
    args = Enum.map_join(params, ", ", &Bloodier.Type.spec(&1.type))
    %{f | params: params, types: types, spec: "#{f.short}(#{args})#{result}"}
  end
end
