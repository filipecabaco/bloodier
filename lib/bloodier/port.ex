defmodule Bloodier.Port do
  @moduledoc """
  Runs a module's Blood code in separate operating system processes.

  Add `port: true` to `use Bloodier`, and the module to your supervision tree:

      defmodule MyApp.Parser do
        use Bloodier, otp_app: :my_app, port: [size: 4, timeout: 1_000]
        ~B"..."
      end

      children = [MyApp.Parser]

  You call the functions as before. What changes:

    * A crash, a stack overflow or a fault in C code raises `Bloodier.PortError`. In a
      NIF it would end the VM.
    * A call can have a time limit, which stops any code, C included.
    * Memory lost in a trap is given back, because the process is replaced.
    * The operating system blocks what `allow:` does not list. The process also starts
      with an empty environment, unless `:env` is allowed.
    * A call costs microseconds, and arguments and results are copied. Prefer a NIF for
      small, frequent calls to code you trust.

  ## Options

    * `:size` - how many processes. Each runs one call at a time. Default 1.
    * `:timeout` - milliseconds a call may run, not counting the wait for its turn. Then its
      process is killed. Default 60,000.
    * `:queue_timeout` - milliseconds a call may wait for its turn. Default 60,000.
    * `:max_queue` - how many calls may wait at once. More are refused. Default 10,000.
    * `:max_calls` - replaces each process after this many calls, for code that leaks.
      Default `:infinity`.
    * `:start_timeout` - milliseconds a process may take to start and make its state.
      Default 10,000.
    * `:max_memory` - bytes the process may hold. It is checked every 10 ms, so a call can
      go over it for a moment. Default `:infinity`.
    * `:max_reply` - bytes one answer may take. A process that sends more is stopped, before the
      VM holds it. A list of many small things takes up to 16 times as much memory as a term.
      Default 64,000,000.
    * `:files` - what `allow: [:fs]` opens, as `[read: ["priv/data"], write: ["/var/cache/app"]]`.
      A folder stands for all it holds, `write:` allows reading too, and each path has to exist.
      Default: every file.
    * `:sandbox` - `false` turns the operating system's limits off. Default `true`.

  They can also be given where the module is started: `{MyApp.Parser, size: 8}`.

  ## State

  A process can keep one value for as long as it lives, such as an index that is slow to
  load. Name its type in `:state`:

      defmodule MyApp.Search do
        use Bloodier, otp_app: :my_app, port: [size: 4], state: :Index

        ~B'''
        pub struct Index { words: Map<str, u64> }

        pub fn build(text: str) -> Index {
            let words: Map<str, u64> = Map.new()
            for w in text.split(" ") { words.update_or_insert_str(w, { => 1 }, { mut n => n += 1 }) }
            Index { words: move words }
        }

        pub fn count(i: Index, word: str) -> u64 { i.words.get_view(word) ?? 0 }
        '''
      end

      children = [{MyApp.Search, start: ["some text"]}]

      MyApp.Search.count("some")

  The one `pub fn` that returns the type makes the value, from the arguments in `:start`. It
  is not a function in Elixir. The others take the value as their first parameter, and you
  call them without it.

  When a process is replaced, after a trap, a crash or a timeout, the new one makes the value
  again from the same arguments. If it cannot be made, callers get a `Bloodier.PortError` that
  says why, and the next call tries again.

  A function changes the value by taking it as `mut`. Each process has a value of its own, so
  this needs `size: 1`. Changes are lost when the process is replaced.

  ## The sandbox

  It uses seccomp and Landlock on Linux, and Seatbelt on macOS. If the system cannot
  set it up, the process does not start. Code with `allow: [:process]` runs without it,
  because the programs it starts may need anything.

  What each entry in `allow:` opens, for all code in the process, C included:

    * `:fs` - every file that the VM's user can read or write, unless `:files` lists some. On
      Linux that includes files about other processes in `/proc`, so use `:files` for code you do
      not fully trust. It limits what is opened. The names, sizes and times of other files can
      still be seen.
    * `:net` - any address, this machine's own services too. It also opens the files that
      name lookup and certificates need. Unix sockets, such as the one of Docker, stay closed
      unless `:fs` opens every file.
    * `:stdio` - standard input. Standard output and error are always those of the VM.

  Answers are checked too. A process that was taken over can return wrong data, but not
  functions, unknown structs or errors other than Bloodier's. If it tries, it is replaced.
  """
  alias Bloodier.{Artifacts, Callback, Port.Worker, PortError, Telemetry}

  @options [
    :size,
    :timeout,
    :queue_timeout,
    :max_queue,
    :max_calls,
    :start_timeout,
    :max_memory,
    :max_reply,
    :files,
    :sandbox
  ]
  @doc false
  def options, do: @options

  @doc false
  def child_spec(module, opts),
    do: %{id: module, start: {__MODULE__, :start_link, [module, opts]}}

  @doc false
  def start_link(module, opts) do
    load_errors()

    # After a new build of the module, its processes start from the new one.
    module
    |> settings(opts)
    |> Map.put(:reload, fn -> settings(module, opts) end)
    |> Worker.start_link()
  end

  # Replies may only use atoms the VM knows, so the ones in errors are loaded first.
  defp load_errors do
    for error <- [Bloodier.ArgumentError, Bloodier.TrapError],
        do: {:module, _} = Code.ensure_loaded(error)

    [_ | _] = Bloodier.TrapError.reasons()
  end

  @doc """
  How busy the processes of a module are: `size:` of them in all, `busy:` running a call,
  `starting:` up, and `queued:` calls that wait for one.
  """
  def status(module), do: GenServer.call(name(module), :status)

  defp settings(module, opts) do
    info = module.__bloodier__()
    {start, opts} = Keyword.pop(opts, :start, [])
    opts = Keyword.merge(info.config.port, opts)
    size = Keyword.get(opts, :size, 1)

    case Keyword.keys(opts) -- @options do
      [] ->
        :ok

      unknown ->
        raise ArgumentError, "unknown options #{inspect(unknown)}, use #{inspect(@options)}"
    end

    limits!(opts)

    %{
      name: name(module),
      module: module,
      library: info.library,
      size: size,
      start: start(module, info, start, size),
      structs: structs(info),
      start_timeout: Keyword.get(opts, :start_timeout, 10_000),
      timeout: Keyword.get(opts, :timeout, 60_000),
      queue_timeout: Keyword.get(opts, :queue_timeout, 60_000),
      max_queue: Keyword.get(opts, :max_queue, 10_000),
      max_calls: Keyword.get(opts, :max_calls, :infinity),
      path: native(info, info.launcher),
      max_reply: Keyword.get(opts, :max_reply, 64_000_000),
      args: args(module, info, opts),
      env?: :env in info.config.allow
    }
  end

  @doc false
  def limits!(opts) do
    # Memory is checked with the arguments of the launcher.
    for {key, value} <- opts, key not in [:files, :sandbox, :max_memory] do
      ok? = is_integer(value) and value > 0
      none? = value == :infinity and key not in [:size, :max_reply]

      if not (ok? or none?),
        do:
          raise(ArgumentError, "`#{key}:` must be a whole number above 0, got #{inspect(value)}")
    end
  end

  # The first call of every process, which makes its state.
  defp start(module, info, args, size) do
    states = Enum.map(info.functions, & &1[:state])

    case Enum.find_index(states, &(&1 == :start)) do
      nil when args == [] ->
        nil

      nil ->
        raise ArgumentError, "#{inspect(module)} has no `state:`, so it takes no `start:`"

      index ->
        f = Enum.at(info.functions, index)

        if length(args) != length(f.args),
          do:
            raise(
              ArgumentError,
              "#{inspect(module)} makes its state with #{f.name}/#{length(f.args)}, " <>
                "so start it as `{#{inspect(module)}, start: [#{Enum.join(f.args, ", ")}]}`"
            )

        if size > 1 and :write in states,
          do:
            raise(
              ArgumentError,
              "#{inspect(module)} changes its state, and each process has its own, " <>
                "so they would differ. Use `size: 1`"
            )

        IO.iodata_to_binary(frame(index, args))
    end
  end

  defp name(module), do: Module.concat(module, Port)

  defp native(info, file),
    do: Path.join(Artifacts.native(info.config.dir || info.config.otp_app), file)

  # What the launcher wants to know, see native_support/port/launcher.c.
  defp args(module, info, opts) do
    [caps | files] = sandbox(module, info.config.allow, opts)
    ["port", memory(opts), caps, native(info, info.library <> ".port") | files]
  end

  defp memory(opts) do
    case Keyword.get(opts, :max_memory, :infinity) do
      :infinity ->
        "0"

      bytes when is_integer(bytes) and bytes > 0 ->
        Integer.to_string(bytes)

      other ->
        raise ArgumentError, "`max_memory:` must be a number of bytes, got #{inspect(other)}"
    end
  end

  defp sandbox(module, allow, opts) do
    on? = Keyword.get(opts, :sandbox, true) and :process not in allow
    files = opts[:files]

    cond do
      files && !on? ->
        raise ArgumentError,
              "#{inspect(module)} has `files:`, but runs without the sandbox that would enforce it. " <>
                "Remove `sandbox: false` or `allow: [:process]`"

      files && :fs not in allow ->
        raise ArgumentError, "#{inspect(module)} has `files:`, which also needs `allow: [:fs]`"

      files ->
        [Enum.join([:base, :paths | allow], ",") | files(files)]

      on? ->
        [Enum.join([:base | allow], ",")]

      true ->
        [Enum.join([:off | allow -- [:fs]], ",")]
    end
  end

  defp files(files) do
    if not Keyword.keyword?(files) or Keyword.keys(files) -- [:read, :write] != [],
      do: raise(ArgumentError, "`files:` is `[read: [..], write: [..]]`, got #{inspect(files)}")

    for {how, paths} <- files, path <- List.wrap(paths) do
      if(how == :read, do: "r", else: "w") <> Path.expand(path)
    end
  end

  @doc false
  # The VM's variables often hold secrets, so the process gets none of them.
  def empty_env, do: for({name, _} <- System.get_env(), do: {String.to_charlist(name), false})

  @doc false
  def call(module, index, name, args, callbacks, state?) do
    Telemetry.span([:bloodier, :port, :call], module, name, args, fn ->
      run(module, index, name, args, callbacks, state?)
    end)
  end

  defp run(module, index, name, args, callbacks, state?) do
    {sent, funs} = Callback.split!(module, name, args, callbacks)
    info = module.__bloodier__()
    structs = structs(info)
    fail = &raise(PortError, module: module, function: name, arity: length(args), reason: &1)

    # Encoding here and decoding here keeps that work off the worker, and off its heap.
    # The process puts its state in place of a first `nil`.
    shift = if state?, do: 1, else: 0
    frame = frame(index, if(state?, do: [nil | sent], else: sent))

    if IO.iodata_length(frame) >= 0xFFFFFFFF, do: fail.(:too_large)
    server = Process.whereis(name(module)) || fail.(:not_started)
    ref = Process.monitor(server, alias: :explicit_unalias)
    send(server, {:run, ref, self(), info.library, frame})

    try do
      wait(server, ref, funs, shift, structs, nil)
    after
      Process.demonitor(ref, [:flush])
      Process.unalias(ref)
    end
    |> case do
      {{:error, reason}, _} ->
        fail.(reason)

      {{:ok, reply, port}, last} ->
        case read(reply, structs) do
          {:ok, value} ->
            value

          {:raised, e} ->
            e |> place(length(args), shift) |> Callback.fail(args, last)

          :broken ->
            send(server, {:distrust, port})
            fail.({:exit, 96})
        end
    end
  end

  # The answer, and the last thing one of the functions returned.
  defp wait(server, ref, funs, shift, structs, last) do
    receive do
      {^ref, {:callback, port, <<at, args::binary>>}} ->
        give_up = fn -> send(server, {:abandon, port}) end

        case term(args, structs) do
          {:ok, args} when is_function(:erlang.map_get(at - shift, funs), length(args)) ->
            value = Callback.run(funs, at - shift, args, give_up)
            send(server, {:answer, port, :erlang.term_to_iovec(value)})
            wait(server, ref, funs, shift, structs, value)

          _ ->
            give_up.()
            {{:error, {:exit, 96}}, last}
        end

      {^ref, answer} ->
        {answer, last}

      {:DOWN, ^ref, _, _, why} ->
        {{:error, if(why == :noproc, do: :not_started, else: :stopped)}, last}
    end
  end

  defp frame(index, args) do
    [
      <<index::16, length(args)>>
      | for arg <- args do
          term = :erlang.term_to_iovec(arg)
          [<<IO.iodata_length(term)::64>> | term]
        end
    ]
  end

  # Errors count the state as an argument, and the caller does not.
  defp place(%{index: index} = e, arity, shift), do: %{e | index: index - shift, arity: arity}
  defp place(%{arity: _} = e, arity, _), do: %{e | arity: arity}
  defp place(e, _, _), do: e

  # -- what a process sends -------------------------------------------------

  # The process may have been taken over, so what it sends is untrusted. A function, or a
  # struct of some other module, could make the VM run code it never meant to. A term can
  # also not make atoms, nor be compressed, since a few bytes could unpack to gigabytes.

  # The structs that a module's functions may return.
  defp structs(info), do: Keyword.values(info.config.structs)

  @doc false
  def read(<<0, term::binary>>, structs), do: term(term, structs)

  def read(<<kind, term::binary>>, _) when kind in [1, 4] do
    case term(term, [Bloodier.ArgumentError, Bloodier.TrapError, ArithmeticError]) do
      {:ok, %Bloodier.ArgumentError{index: i} = e} when is_integer(i) -> {:raised, e}
      {:ok, %Bloodier.TrapError{detail: text} = e} when is_binary(text) -> {:raised, e}
      {:ok, %ArithmeticError{message: text} = e} when is_binary(text) -> {:raised, e}
      _ -> :broken
    end
  end

  def read(_, _), do: :broken

  defp term(<<131, tag, _::binary>> = data, structs) when tag != 80 do
    term = :erlang.binary_to_term(data, [:safe])
    if plain?(term, structs), do: {:ok, term}, else: :broken
  rescue
    ArgumentError -> :broken
  end

  defp term(_, _), do: :broken

  defp plain?(t, _) when is_number(t) or is_atom(t) or is_binary(t), do: true
  defp plain?([head | tail], structs), do: plain?(head, structs) and plain?(tail, structs)
  defp plain?([], _), do: true
  defp plain?(t, structs) when is_tuple(t), do: t |> Tuple.to_list() |> plain?(structs)

  defp plain?(%{__struct__: name} = t, structs),
    do: name in structs and t |> Map.delete(:__struct__) |> plain?(structs)

  defp plain?(t, structs) when is_map(t), do: t |> Map.to_list() |> plain?(structs)
  defp plain?(_, _), do: false
end
