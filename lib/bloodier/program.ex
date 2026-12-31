defmodule Bloodier.Program do
  @moduledoc """
  Runs a whole program from Elixir: one you write in Blood, or any other.

      defmodule MyApp.Shout do
        use Bloodier.Program, otp_app: :my_app

        ~B\"\"\"
        pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError, std.Malformed, std.io.TooLong } {
            let lines = std.io.StdinLineReader.new(std.io.Options.default())
            let out = std.io.StdoutWriter.new()
            while lines.next_line()? is .Some(line) {
                out.write_str(std.text.upper(line))?
                out.write_byte(10)?
            }
            std.io.StdoutWriter.finish(move out)?
        }
        \"\"\"
      end

      MyApp.Shout.run([], input: "hello\n")
      #=> {"HELLO\n", 0}

      # Any size, in constant memory.
      input = File.stream!("big.log", 65_536)
      [] |> MyApp.Shout.stream(input: input) |> Enum.into(File.stream!("out.log"))

  What plain ports leave to you is done here:

    * The program sees the end of its input, so filters such as `sort` finish.
    * Neither side runs ahead: input is read, and output made, only as fast as the other
      side takes it.
    * When the caller stops, crashes or runs out of time, the program and everything it
      started are killed. The same happens if the VM is killed.
    * The program gets only a few harmless environment variables, not the VM's secrets.

  Arguments are passed as they are, without a shell. No process of yours is needed: the
  program belongs to the process that calls `run/2` or reads the stream.

  ## Options for `use`

    * `:otp_app` - required, the application whose `priv/native` holds the program.
    * One source: `~B` code with a `pub fn main`, `:crate` for a Blood package, or `:path`
      for a program that is already installed, such as `path: "/usr/bin/sort"`.
    * `:entry` - the function a crate starts with. Default `"<package>.main"`.
    * `:allow` - for `~B` code, what it may touch besides standard input and output, as in
      `Bloodier`. Blood's compiler enforces it. A crate says the same as `caps:` in its
      package.blood, and `allow:` has to cover those.
    * `:deps` - official Blood packages for `~B` code.

  The operating system's sandbox is for `Bloodier.Port` only. A program may do whatever
  the user running the VM may do, so attach only programs you trust.

  ## Options for `run/2` and `stream/2`

    * `:input` - iodata, or an enumerable of iodata that is read as the program asks.
    * `:env` - more variables: `[{"NAME", "value"}]`.
    * `:cd` - the folder to run in.
    * `:stderr` - `:merge` adds the error output to the output. By default it goes to the VM's.
    * `:timeout` - milliseconds for everything. Default `:infinity`.
  """

  alias Bloodier.{Artifacts, Compiler, Config, PortError, Stage, Toolchain}

  @options [:otp_app, :crate, :path, :entry, :allow, :deps]
  @run_options [:input, :env, :cd, :stderr, :timeout]
  @keep ~w(PATH HOME LANG LC_ALL TZ TMPDIR)
  @piece 65_536

  defmacro __using__(opts) do
    quote do
      @bloodier_opts unquote(opts)
      Module.register_attribute(__MODULE__, :bloodier_code, accumulate: true)
      import Bloodier, only: [sigil_B: 2]
      @before_compile Bloodier.Program
    end
  end

  defmacro __before_compile__(env) do
    opts = Module.get_attribute(env.module, :bloodier_opts)
    code = Module.get_attribute(env.module, :bloodier_code)
    info = build(env, opts, code)
    external = if crate = opts[:crate], do: Stage.crate_files(Path.expand(crate)), else: []

    quote do
      for path <- unquote(external), do: @external_resource(path)

      @doc false
      def __bloodier_program__, do: unquote(Macro.escape(info))

      @doc false
      def __mix_recompile__?, do: Bloodier.Program.lost?(__bloodier_program__())

      @doc "Runs the program and returns `{output, exit_status}`. See `Bloodier.Program`."
      def run(args \\ [], opts \\ []), do: Bloodier.Program.run(__MODULE__, args, opts)

      @doc """
      Runs the program as a stream of its output, in pieces of up to 64 KB. Raises
      `Bloodier.PortError` at the end if the exit status is not 0. See `Bloodier.Program`.
      """
      def stream(args \\ [], opts \\ []), do: Bloodier.Program.stream(__MODULE__, args, opts)
    end
  end

  @doc false
  def lost?(info), do: Enum.any?([info[:file], info.launcher], &(&1 && Artifacts.lost?(info, &1)))

  # -- building -------------------------------------------------------------

  defp build(env, opts, code) do
    fail = Config.failer(env)
    Config.known!(Keyword.keys(opts), @options, "option", fail)
    Config.otp_app!(opts[:otp_app], fail)
    target = Toolchain.target!()

    if opts[:path] do
      if code != [] or opts[:crate],
        do:
          fail.(
            "`path:` names a finished program, but there is Blood code too",
            "keep one of them"
          )

      config = Config.place(%{})

      %{
        at: config.dir || opts[:otp_app],
        dir: config.dir,
        path: opts[:path],
        launcher: Compiler.launcher(Artifacts.dir!(config), target)
      }
    else
      config =
        env
        |> Config.new(Keyword.take(opts, [:otp_app, :crate, :allow, :deps]), code)
        |> Map.merge(%{program: opts[:entry] || :main, port: []})

      priv = Artifacts.dir!(config)

      key =
        Config.key(
          {config.source_hash, Config.builders_hash(), config.source, config.program,
           Toolchain.blood_version(), Toolchain.cpu(config), target}
        )

      file = "#{config.name}-#{key}.port"
      out = Path.join(priv, file)

      if not File.exists?(out),
        do: Artifacts.replace(config, priv, out, &Compiler.program(config, &1))

      %{
        at: config.dir || config.otp_app,
        dir: config.dir,
        file: file,
        launcher: Compiler.launcher(priv, target)
      }
    end
  end

  # -- running --------------------------------------------------------------

  @doc false
  def run(module, args, opts) do
    {status, pieces} =
      module
      |> events(args, opts)
      |> Enum.reduce({nil, []}, fn
        {:data, data}, {_, acc} -> {nil, [acc | data]}
        {:status, status}, {_, acc} -> {status, acc}
      end)

    {IO.iodata_to_binary(pieces), status}
  end

  @doc false
  def stream(module, args, opts) do
    module
    |> events(args, opts)
    |> Stream.flat_map(fn
      {:data, data} -> [data]
      {:status, 0} -> []
      {:status, status} -> fail(module, {:exit, status})
    end)
  end

  defp fail(module, reason), do: raise(PortError, module: module, reason: reason)

  defp events(module, args, opts) do
    case Keyword.keys(opts) -- @run_options do
      [] -> :ok
      bad -> raise ArgumentError, "unknown options #{inspect(bad)}, use #{inspect(@run_options)}"
    end

    Stream.resource(fn -> open(module, args, opts) end, &next/1, &close/1)
  end

  defp open(module, args, opts) do
    info = module.__bloodier_program__()
    native = Artifacts.native(info.at)
    program = info[:path] || Path.join(native, info.file)
    merge = if opts[:stderr] == :merge, do: "1", else: "0"

    port =
      Port.open(
        {:spawn_executable, String.to_charlist(Path.join(native, info.launcher))},
        [
          :binary,
          :exit_status,
          :nouse_stdio,
          packet: 4,
          args: [merge, program | args],
          env: env(opts[:env] || [])
        ] ++ if(opts[:cd], do: [cd: opts[:cd]], else: [])
      )

    # A little ahead, so that the program need not wait for each piece to be asked for.
    for _ <- 1..4, do: Port.command(port, <<2>>)
    timeout = Keyword.get(opts, :timeout, :infinity)

    state = %{
      module: module,
      port: port,
      input: input(opts[:input]),
      deadline: if(timeout != :infinity, do: now() + timeout)
    }

    feed(state)
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp env(more) do
    more = Map.new(more, fn {k, v} -> {to_string(k), v} end)

    removed =
      for {name, _} <- System.get_env(),
          name not in @keep,
          not is_map_key(more, name),
          do: {String.to_charlist(name), false}

    removed ++ Enum.map(more, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
  end

  defp next(%{port: nil} = state), do: {:halt, state}

  defp next(%{port: port} = state) do
    left = if state.deadline, do: max(state.deadline - now(), 0), else: :infinity

    receive do
      {^port, {:data, <<0, data::binary>>}} ->
        command(port, <<2>>)
        {[{:data, data}], state}

      {^port, {:data, <<2>>}} ->
        {[], feed(state)}

      {^port, {:data, <<1, status>>}} ->
        close(state)
        {[{:status, status}], %{state | port: nil}}

      {^port, {:data, <<3, why::binary>>}} ->
        close(state)
        fail(state.module, {:start, why})

      {^port, {:exit_status, status}} ->
        close(state)
        fail(state.module, {:start, "the launcher ended with status #{status}"})
    after
      left ->
        close(state)
        fail(state.module, :timeout)
    end
  end

  # The launcher asks for the next piece once the program has taken the last one.
  defp feed(state) do
    case state.input.() do
      {:ok, data, rest} ->
        command(state.port, [<<0>> | data])
        %{state | input: rest}

      :done ->
        command(state.port, <<1>>)
        %{state | input: fn -> :done end}
    end
  end

  defp input(nil), do: fn -> :done end

  defp input(data) when is_binary(data) do
    fn ->
      case data do
        "" -> :done
        <<piece::binary-size(@piece), rest::binary>> -> {:ok, piece, input(rest)}
        _ -> {:ok, data, input("")}
      end
    end
  end

  defp input(data) when is_list(data), do: data |> IO.iodata_to_binary() |> input()

  defp input(data),
    do: pull(&Enumerable.reduce(data, &1, fn piece, _ -> {:suspend, piece} end))

  defp pull(continue) do
    fn ->
      case continue.({:cont, nil}) do
        {:suspended, piece, continue} -> {:ok, piece, pull(continue)}
        # A stream that knows its end, such as `Stream.take/2`, gives the last piece with it.
        {_, nil} -> :done
        {_, piece} -> {:ok, piece, input(nil)}
      end
    end
  end

  # The launcher may have ended already. Its last words are still in the mailbox.
  defp command(port, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> false
  end

  defp close(%{port: nil}), do: :ok

  defp close(%{port: port}) do
    Process.unlink(port)

    try do
      Port.close(port)
    rescue
      ArgumentError -> true
    end

    flush(port)
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
      {:EXIT, ^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end
end
