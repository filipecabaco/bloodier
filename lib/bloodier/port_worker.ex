defmodule Bloodier.Port.Worker do
  @moduledoc false
  # Owns the operating system processes of one module, and gives each one call at a
  # time from a shared queue. When a port closes, the launcher ends its process, even in the
  # middle of a call.
  #
  # A caller sends `{:run, reply_to, pid, library, frame}` and gets `{ref, answer}`, or before
  # that any number of `{ref, {:callback, port, data}}`, each of which it answers. `library`
  # is the build the frame was made for, since functions go by their number.
  #
  # Frames start with their size in 4 bytes. They are put together here and not by
  # `packet: 4`, which makes room for as much as a process says it will send.
  #
  # For each port the state has a map with its `status`:
  #
  #   * `:starting`
  #   * `:idle`
  #   * `:busy`, for the caller `pid`, which `reply_to` reaches, until `deadline`. `asked?` says
  #     that it waits for a function of the caller.
  #
  # `left` is how many more calls it may run. `timer` outlives a call, since most end long before
  # it goes off, and one for each would cost more than the rest of the work here. `monitor` watches
  # `pid` and outlives a call too, for the next one from the same process: to start and to stop
  # watching each wake the caller, which took a third of the time of a call.
  use GenServer

  require Logger
  alias Bloodier.{PortError, Telemetry}

  @first_retry 100
  @last_retry 30_000

  def start_link(args), do: GenServer.start_link(__MODULE__, args, name: args.name)

  @impl true
  def init(args) do
    # Losing a port must not take the others down.
    Process.flag(:trap_exit, true)

    own = %{
      ports: %{},
      parts: %{},
      queue: :queue.new(),
      queued: 0,
      queue_timer: nil,
      broken: nil,
      retry: nil,
      delay: @first_retry
    }

    {:ok, args |> Map.merge(own) |> fill()}
  end

  @impl true
  def handle_call(:status, _, state) do
    count = fn status -> Enum.count(state.ports, fn {_, p} -> p.status == status end) end
    now = %{busy: count.(:busy), starting: count.(:starting)}
    {:reply, Map.merge(now, %{size: state.size, queued: state.queued}), state}
  end

  @impl true
  def handle_info({:run, _, _, library, _} = run, %{library: library} = state),
    do: {:noreply, accept(run, state)}

  # The module was compiled again since the processes started.
  def handle_info({:run, reply_to, _, library, _} = run, state) do
    case reload(state) do
      {:ok, %{library: ^library} = state} ->
        {:noreply, accept(run, state)}

      {:ok, state} ->
        send(reply_to, {reply_to, {:error, outdated()}})
        {:noreply, state}

      {:error, why} ->
        send(reply_to, {reply_to, {:error, {:start, why}}})
        {:noreply, state}
    end
  end

  def handle_info({:answer, port, frame}, state) do
    case state.ports do
      %{^port => %{status: :busy, asked?: true}} ->
        give(port, frame)
        {:noreply, put_in(state.ports[port].asked?, false)}

      _ ->
        {:noreply, state}
    end
  end

  # The caller gave up in the middle, because its own function raised.
  def handle_info({:abandon, port}, state), do: {:noreply, lost(state, port, nil)}

  # It answered with something no Blood function returns. It may have a new caller by now.
  def handle_info({:distrust, port}, state), do: {:noreply, lost(state, port, {:exit, 96})}

  def handle_info({port, {:data, data}}, state) when is_port(port),
    do: {:noreply, gather(state, port, data)}

  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    reason =
      case {state.ports[port], status} do
        {%{status: :starting}, 97} -> {:start, "it used more than `max_memory:`"}
        {%{status: :starting}, _} -> {:start, "it ended with status #{status}"}
        {_, 97} -> :memory
        _ -> {:exit, status}
      end

    {:noreply, lost(state, port, reason)}
  end

  def handle_info({:timeout, timer, :queue}, %{queue_timer: timer} = state),
    do: {:noreply, sweep(%{state | queue_timer: nil})}

  def handle_info({:timeout, timer, :retry}, %{retry: timer} = state),
    do: {:noreply, fill(%{state | retry: nil})}

  def handle_info({:timeout, timer, port}, state) do
    case state.ports[port] do
      %{timer: ^timer, status: :starting} ->
        why = "it was not ready in #{state.start_timeout} ms, see `start_timeout:`"
        {:noreply, lost(state, port, {:start, why})}

      %{timer: ^timer, status: :idle} ->
        {:noreply, put_in(state.ports[port].timer, nil)}

      # It was set for this call or an earlier one.
      %{timer: ^timer, status: :busy, deadline: deadline} ->
        case deadline - now() do
          left when left > 0 -> {:noreply, put_in(state.ports[port].timer, timer(left, port))}
          _ -> {:noreply, lost(state, port, :timeout)}
        end

      _ ->
        {:noreply, state}
    end
  end

  # Nobody waits for the answer any more, so the work stops too.
  def handle_info({:DOWN, monitor, :process, _, _}, state) do
    case Enum.find(state.ports, &match?({_, %{monitor: ^monitor}}, &1)) do
      {port, %{status: :busy}} -> {:noreply, lost(state, port, nil)}
      {port, idle} -> {:noreply, put_in(state.ports[port], %{idle | pid: nil, monitor: nil})}
      nil -> {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  # -- the queue ------------------------------------------------------------

  defp accept({:run, reply_to, pid, library, frame}, state) do
    # Once every process has failed to start, each new call makes one more attempt.
    state = if state.ports == %{}, do: open(%{state | broken: nil}), else: state

    refused =
      cond do
        # That attempt failed at once, so nothing is left that could answer.
        state.ports == %{} -> state.broken
        # The caller is in a function that Blood called, and holds every process there is.
        Enum.all?(state.ports, &match?({_, %{status: :busy, pid: ^pid}}, &1)) -> :nested
        state.queued >= state.max_queue -> :overloaded
        true -> nil
      end

    if refused do
      send(reply_to, {reply_to, {:error, refused}})
      state
    else
      call = {reply_to, pid, library, frame, deadline(state.queue_timeout)}
      state = next(%{state | queue: :queue.in(call, state.queue), queued: state.queued + 1})
      if state.queued > 0 and state.queue_timer == nil, do: sweep(state), else: state
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(ms), do: now() + ms
  defp now, do: System.monotonic_time(:millisecond)

  # Gives up on the calls that waited too long. The first in the queue is always the oldest.
  defp sweep(state) do
    with {:value, {reply_to, _, _, _, deadline}} when is_integer(deadline) <-
           :queue.peek(state.queue) do
      case deadline - now() do
        left when left > 0 ->
          %{state | queue_timer: :erlang.start_timer(left, self(), :queue)}

        _ ->
          send(reply_to, {reply_to, {:error, :queue_timeout}})
          sweep(%{state | queue: :queue.drop(state.queue), queued: state.queued - 1})
      end
    else
      _ -> state
    end
  end

  defp next(%{queued: 0} = state), do: state

  defp next(state) do
    with {port, idle} <- Enum.find(state.ports, &match?({_, %{status: :idle}}, &1)) do
      {{:value, {reply_to, pid, library, frame, _}}, queue} = :queue.out(state.queue)
      state = %{state | queue: queue, queued: state.queued - 1}

      cond do
        node(pid) == node() and not Process.alive?(pid) ->
          next(state)

        library != state.library ->
          send(reply_to, {reply_to, {:error, outdated()}})
          next(state)

        true ->
          busy = %{
            status: :busy,
            reply_to: reply_to,
            pid: pid,
            monitor: watch(idle, pid),
            asked?: false,
            deadline: deadline(state.timeout),
            timer: idle.timer || timer(state.timeout, port),
            left: if(idle.left == :infinity, do: :infinity, else: idle.left - 1)
          }

          state = next(put_in(state.ports[port], busy))
          give(port, frame)
          state
      end
    else
      nil -> state
    end
  end

  defp outdated,
    do: {:start, "the module was compiled again, and this call came from the version before"}

  # -- what a process sends -------------------------------------------------

  # `parts` has what came of an unfinished frame: the first bytes of its size, or how much is
  # missing and the pieces so far.
  defp gather(state, port, _) when not is_map_key(state.ports, port), do: state

  defp gather(state, port, data) do
    case Map.get(state.parts, port, "") do
      {missing, pieces} -> add(state, port, missing, pieces, data)
      head -> size(state, port, head <> data)
    end
  end

  defp size(state, port, <<size::32, _::binary>>) when size > state.max_reply,
    do: lost(state, port, {:reply_too_large, state.max_reply})

  defp size(state, port, <<size::32, data::binary>>), do: add(state, port, size, [], data)
  defp size(state, port, head), do: put_in(state.parts[port], head)

  defp add(state, port, missing, pieces, data) when byte_size(data) < missing,
    do: put_in(state.parts[port], {missing - byte_size(data), [pieces | data]})

  defp add(state, port, missing, pieces, data) do
    <<last::binary-size(^missing), rest::binary>> = data
    frame = if pieces == [], do: last, else: IO.iodata_to_binary([pieces | last])
    state = heard(%{state | parts: Map.delete(state.parts, port)}, port, frame)
    if rest == "", do: state, else: gather(state, port, rest)
  end

  # One whole frame, from a process that is still in use.
  defp heard(state, port, <<kind, rest::binary>> = data) do
    was = state.ports[port]

    case {kind, was.status} do
      # With `state:`, a process first makes its own. Until then it is still starting.
      {2, :starting} when state.start != nil ->
        give(port, state.start)
        state

      {ready, :starting} when ready in [0, 2] ->
        case ready == 0 && started(data, state) do
          {:error, why} ->
            lost(state, port, {:start, why})

          _ ->
            release(was)
            was = %{left: state.max_calls, timer: nil, pid: nil, monitor: nil}
            next(idle(%{state | delay: @first_retry}, port, was))
        end

      {kind, :starting} when kind in [1, 4] ->
        lost(state, port, {:start, started(data, state) |> elem(1)})

      {3, :starting} ->
        lost(state, port, {:start, rest})

      # One question at a time, or a process could fill the caller's mailbox.
      {5, :busy} when not was.asked? ->
        send(was.reply_to, {was.reply_to, {:callback, port, rest}})
        put_in(state.ports[port].asked?, true)

      # After a trap the process has lost memory and maybe locks, so it is replaced.
      {4, :busy} ->
        lost(state, port, {:ok, data, port})

      {kind, :busy} when kind != 5 ->
        state = idle(state, port, was)
        # To send is the last thing done, here and in `next/1`. The process it wakes then runs on
        # this scheduler, and not on another that finds it waiting, which takes longer.
        state = if was.left > 0, do: next(state), else: state
        send(was.reply_to, {was.reply_to, {:ok, data, port}})
        if was.left == 0, do: replace(state, port), else: state

      _ ->
        lost(state, port, {:exit, 96})
    end
  end

  defp heard(state, port, ""), do: lost(state, port, {:exit, 96})

  defp idle(state, port, was) do
    kept = Map.take(was, [:left, :timer, :pid, :monitor])
    put_in(state.ports[port], Map.put(kept, :status, :idle))
  end

  defp give(port, frame),
    do: send(port, {self(), {:command, [<<IO.iodata_length(frame)::32>> | frame]}})

  # -- starting and ending processes ----------------------------------------

  defp release(%{timer: timer} = was) do
    unwatch(was)
    if timer, do: :erlang.cancel_timer(timer)
  end

  defp watch(%{pid: pid, monitor: monitor}, pid), do: monitor

  defp watch(idle, pid) do
    unwatch(idle)
    Process.monitor(pid)
  end

  defp unwatch(%{monitor: monitor}) when monitor != nil, do: Process.demonitor(monitor, [:flush])
  defp unwatch(_), do: true

  # Drops a process and starts another. `reason` is the answer for its caller, if any.
  defp lost(state, port, reason) do
    case state.ports[port] do
      nil ->
        state

      was ->
        report(state, reason)
        answer = if match?({:ok, _, _}, reason), do: reason, else: {:error, reason}

        if was.status == :busy and reason != nil, do: send(was.reply_to, {was.reply_to, answer})

        # Trying at once would fail in the same way, again and again.
        if was.status == :starting,
          do: state |> drop(port) |> broken(reason),
          else: replace(state, port)
    end
  end

  defp replace(state, port), do: state |> drop(port) |> open() |> next()

  defp drop(state, port) do
    release(state.ports[port])
    shut(port)
    %{state | parts: Map.delete(state.parts, port), ports: Map.delete(state.ports, port)}
  end

  # The caller went away by itself, or the process did its share of calls.
  defp report(_, nil), do: :ok

  defp report(state, reason) do
    trap? = match?({:ok, _, _}, reason)
    metadata = %{module: state.module, reason: if(trap?, do: :trap, else: reason)}
    Telemetry.execute([:bloodier, :port, :exit], %{queued: state.queued}, metadata)

    if not trap?,
      do:
        Logger.warning(fn ->
          "Bloodier is replacing a process. " <>
            Exception.message(%PortError{module: state.module, reason: reason})
        end)
  end

  # Tries again later, and less often each time.
  defp broken(state, reason) do
    state =
      if state.ports == %{} do
        for {reply_to, _, _, _, _} <- :queue.to_list(state.queue),
            do: send(reply_to, {reply_to, {:error, reason}})

        %{state | queue: :queue.new(), queued: 0, broken: reason}
      else
        state
      end

    if state.retry,
      do: state,
      else: %{
        state
        | retry: :erlang.start_timer(state.delay, self(), :retry),
          delay: min(state.delay * 2, @last_retry)
      }
  end

  # Starts as many processes as are missing.
  defp fill(state),
    do:
      Enum.reduce(1..(state.size - map_size(state.ports))//1, state, fn _, state ->
        open(state)
      end)

  defp open(state) do
    port =
      Port.open({:spawn_executable, String.to_charlist(state.path)}, [
        :binary,
        :exit_status,
        :nouse_stdio,
        args: state.args,
        # Now, and not when the module started, since variables are also set later.
        env: if(state.env?, do: [], else: Bloodier.Port.empty_env())
      ])

    put_in(state.ports[port], %{status: :starting, timer: timer(state.start_timeout, port)})
  rescue
    e in ErlangError ->
      reason = {:start, "#{state.path}: #{inspect(e.original)}"}
      report(state, reason)
      broken(state, reason)
  end

  # Takes the new version of the module. Calls that are running may finish.
  defp reload(state) do
    fresh = Map.merge(state, state.reload.())

    if fresh.library == state.library do
      {:ok, state}
    else
      {:ok,
       Enum.reduce(state.ports, fresh, fn
         {port, %{status: :busy}}, state ->
           put_in(state.ports[port].left, 0)

         {port, _}, state ->
           state |> drop(port) |> open()
       end)}
    end
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  defp timer(:infinity, _), do: nil
  defp timer(ms, port), do: :erlang.start_timer(ms, self(), port)

  # What the function that makes the state answered.
  defp started(data, state) do
    case Bloodier.Port.read(data, state.structs) do
      {:raised, e} -> {:error, Exception.message(e)}
      {:ok, {:error, reason}} -> {:error, "its state could not be made: #{inspect(reason)}"}
      {:ok, _} -> :ok
      :broken -> {:error, "it broke the protocol with Elixir"}
    end
  end

  defp shut(port) do
    Port.close(port)
  rescue
    # It has ended by itself.
    ArgumentError -> true
  end
end
