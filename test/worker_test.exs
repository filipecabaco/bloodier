defmodule Bloodier.WorkerTest do
  # Shell scripts stand in for the program behind a port, to do what a real one never should.
  # They read calls on descriptor 3 and answer on 4.
  use ExUnit.Case, async: true

  alias Bloodier.Port.Worker

  @moduletag :tmp_dir
  @ready ~S(printf '\000\000\000\001\002' >&4) <> "\n"

  defp worker(dir, script, opts \\ []) do
    path = Path.join(dir, "program")
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o755)
    args = %{name: nil, module: __MODULE__, library: "a", size: 1, start: nil, structs: []}
    args = Map.merge(args, %{timeout: :infinity, args: [], env?: false, path: path})
    args = Map.merge(args, %{start_timeout: 5_000, max_reply: 1_000, max_calls: :infinity})
    args = Map.merge(args, %{queue_timeout: :infinity, max_queue: 10})
    start_supervised!({__MODULE__, Map.merge(args, Map.new(opts))})
  end

  def child_spec(args), do: %{id: Worker, start: {GenServer, :start_link, [Worker, args]}}

  defp call(server) do
    send(server, {:run, self(), self(), "a", [<<0::16, 0>>]})
    me = self()
    assert_receive {^me, answer}, 5_000
    answer
  end

  test "each call has all of its time, whatever earlier ones used", %{tmp_dir: dir} do
    # Answers at once, then after 0.4 s, and then never.
    script = """
    #{@ready}
    for wait in 0 0.4 30; do
      head -c 7 <&3 >/dev/null; sleep $wait; printf '\\000\\000\\000\\003\\000\\203\\152' >&4
    done
    """

    server = worker(dir, script, timeout: 600)
    assert {:ok, <<0, 131, 106>>, _} = call(server)
    Process.sleep(400)
    # The timer of the first call goes off in the middle of this one.
    assert {:ok, <<0, 131, 106>>, _} = call(server)
    {us, answer} = :timer.tc(fn -> call(server) end)
    assert answer == {:error, :timeout}
    assert us in 590_000..3_000_000
  end

  test "work stops when its caller dies", %{tmp_dir: dir} do
    # Each program answers once, and would then be busy for as long as the test may take.
    script = """
    #{@ready}
    head -c 7 <&3 >/dev/null; printf '\\000\\000\\000\\003\\000\\203\\152' >&4
    head -c 7 <&3 >/dev/null; exec sleep 60
    """

    server = worker(dir, script)
    me = self()

    # The one that dies is new to the program, or made the call before too.
    for calls <- [1, 2] do
      if calls == 1, do: assert({:ok, _, _} = call(server))
      caller = spawn(fn -> for _ <- 1..calls, do: send(me, {:answered, call(server)}) end)
      if calls == 2, do: assert_receive({:answered, {:ok, _, _}}, 5_000)
      Process.sleep(20)
      assert %{busy: 1} = GenServer.call(server, :status)

      Process.exit(caller, :kill)
      Process.sleep(20)
      assert %{busy: 0} = GenServer.call(server, :status)
    end
  end

  test "a caller that dies after its answer does no harm", %{tmp_dir: dir} do
    script = """
    #{@ready}
    while true; do
      [ "$(head -c 7 <&3 | wc -c)" -eq 7 ] || exit
      printf '\\000\\000\\000\\003\\000\\203\\152' >&4
    done
    """

    server = worker(dir, script)
    {:ok, _, port} = Task.await(Task.async(fn -> call(server) end))
    Process.sleep(20)
    assert %{busy: 0, starting: 0} = GenServer.call(server, :status)
    assert {:ok, _, ^port} = call(server)
  end

  test "a program that cannot start says why", %{tmp_dir: dir} do
    for {script, opts, why} <- [
          {"exit 97", [], ~r/more than `max_memory:`/},
          {"exit 3", [], ~r/ended with status 3/},
          {"sleep 5", [start_timeout: 100], ~r/not ready in 100 ms, see `start_timeout:`/},
          # Kind 3 is the reason in the program's own words.
          {~S(printf '\000\000\000\005\003nope' >&4; sleep 5), [], ~r/^nope$/},
          {"", [path: Path.join(dir, "missing")], ~r/missing: :enoent/}
        ] do
      server = worker(dir, script, opts)
      assert {:error, {:start, message}} = call(server)
      assert message =~ why
      stop_supervised!(Worker)
    end
  end

  test "a program that starts by breaking the protocol is not used", %{tmp_dir: dir} do
    # A frame with nothing in it, a callback before any call, and an answer that is no term.
    for {frame, reason} <- [
          {~S(\000\000\000\000), {:exit, 96}},
          {~S(\000\000\000\002\005x), {:exit, 96}},
          {~S(\000\000\000\002\001x), {:start, "it broke the protocol with Elixir"}},
          {~S(\377\377\377\377), {:reply_too_large, 1_000}}
        ] do
      server = worker(dir, "printf '#{frame}' >&4; sleep 5")
      assert call(server) == {:error, reason}
      stop_supervised!(Worker)
    end
  end

  test "a program that breaks the protocol later is replaced", %{tmp_dir: dir} do
    # Reads one call: 4 bytes of size, then 3. The first program answers with an empty frame.
    script = """
    #{@ready}
    dd bs=1 count=7 <&3 >/dev/null 2>&1
    if [ -e #{dir}/seen ]; then printf '\\000\\000\\000\\002\\000k' >&4
    else touch #{dir}/seen; printf '\\000\\000\\000\\000' >&4; fi
    sleep 5
    """

    server = worker(dir, script)
    assert call(server) == {:error, {:exit, 96}}
    assert {:ok, <<0, "k">>, port} = call(server)
    assert is_port(port)
  end

  test "frames may come in any number of pieces, and several at once", %{tmp_dir: dir} do
    script = """
    printf '\\000\\000' >&4; sleep 0.05; printf '\\000\\001' >&4; sleep 0.05; printf '\\002' >&4
    dd bs=1 count=7 <&3 >/dev/null 2>&1
    printf '\\000' >&4; sleep 0.05; printf '\\000\\000\\006\\000he' >&4; sleep 0.05; printf 'll' >&4
    sleep 0.05
    printf 'o' >&4
    dd bs=1 count=7 <&3 >/dev/null 2>&1
    printf '\\000\\000\\000\\002\\005x\\000\\000\\000\\002\\000y' >&4
    sleep 5
    """

    server = worker(dir, script)
    assert {:ok, <<0, "hello">>, _} = call(server)
    me = self()
    assert {:callback, port, "x"} = call(server)
    assert_receive {^me, {:ok, <<0, "y">>, ^port}}, 5_000
  end

  test "an answer nobody asked for ends the program", %{tmp_dir: dir} do
    # Two answers to one call: the second could reach the next caller.
    script = """
    #{@ready}
    dd bs=1 count=7 <&3 >/dev/null 2>&1
    echo >> #{dir}/starts
    printf '\\000\\000\\000\\002\\000a\\000\\000\\000\\002\\000b' >&4
    sleep 5
    """

    server = worker(dir, script)
    assert {:ok, <<0, "a">>, first} = call(server)
    assert {:ok, <<0, "a">>, second} = call(server)
    assert first != second
    refute_received {_, {:ok, <<0, "b">>, _}}
  end

  # Answers every call with its own process number.
  @echo @ready <>
          """
          while [ "$(dd bs=1 count=7 <&3 2>/dev/null | wc -c)" -eq 7 ]; do
            sleep 0.05
            printf '\\000\\000\\000\\011\\000%8d' $$ >&4
          done
          """

  defp pid({:ok, <<0, pid::binary>>, _}), do: pid

  test "a pool grows back after a failed start", %{tmp_dir: dir} do
    # Fails until the file is there.
    script = "[ -e #{dir}/fine ] || exit 3\n" <> @echo
    server = worker(dir, script, size: 3)
    assert {:error, {:start, _}} = call(server)
    File.write!(Path.join(dir, "fine"), "")
    assert Bloodier.Sample.eventually(fn -> map_size(:sys.get_state(server).ports) == 3 end)
    assert {:ok, _, _} = call(server)
  end

  test "calls that wait too long, or are too many, are refused", %{tmp_dir: dir} do
    server = worker(dir, @ready <> "sleep 5", queue_timeout: 100, max_queue: 2)
    assert Bloodier.Sample.eventually(fn -> GenServer.call(server, :status).starting == 0 end)
    tasks = for _ <- 1..5, do: Task.async(fn -> call(server) end)
    replies = for %{pid: pid} <- tasks, do: pid
    # One runs, two wait, and two are too many.
    assert Bloodier.Sample.eventually(fn -> Enum.count(replies, &Process.alive?/1) == 1 end)
    left = Enum.map(tasks, &Task.yield(&1, 0)) |> Enum.reject(&is_nil/1) |> Enum.map(&elem(&1, 1))
    assert Enum.frequencies(left) == %{{:error, :queue_timeout} => 2, {:error, :overloaded} => 2}
    assert %{busy: 1, queued: 0, size: 1} = GenServer.call(server, :status)
    for pid <- replies, Process.alive?(pid), do: Process.unlink(pid) && Process.exit(pid, :kill)
  end

  test "a process is replaced after `max_calls:`", %{tmp_dir: dir} do
    server = worker(dir, @echo, max_calls: 2)
    assert [a, a, b, b, _] = for(_ <- 1..5, do: server |> call() |> pid())
    assert a != b
  end

  test "a new build is taken when a call asks for it", %{tmp_dir: dir} do
    me = self()

    reload = fn ->
      send(me, :reloaded)
      %{library: "b"}
    end

    server = worker(dir, @echo, reload: reload)
    old = server |> call() |> pid()

    run = fn library ->
      send(server, {:run, me, me, library, [<<0::16, 0>>]})
      assert_receive {^me, answer}, 5_000
      answer
    end

    assert pid(run.("b")) != old
    assert_received :reloaded
    assert {:error, {:start, "the module was compiled again" <> _}} = run.("a")
    assert {:ok, _, _} = run.("b")
  end

  test "a process may ask one thing at a time", %{tmp_dir: dir} do
    flood = """
    #{@ready}
    dd bs=1 count=7 <&3 >/dev/null 2>&1
    printf '\\000\\000\\000\\002\\005x\\000\\000\\000\\002\\005y' >&4
    sleep 5
    """

    server = worker(dir, flood)
    assert {:callback, _, "x"} = call(server)
    me = self()
    assert_receive {^me, {:error, {:exit, 96}}}, 5_000
    refute_received {_, {:callback, _, "y"}}
  end

  test "stray messages change nothing", %{tmp_dir: dir} do
    server = worker(dir, @ready <> "sleep 5")
    closed = Port.open({:spawn, "true"}, [])

    for message <- [
          :hello,
          {:timeout, make_ref(), closed},
          {:DOWN, make_ref(), :process, self(), :normal},
          {:answer, closed, "x"},
          {:abandon, closed},
          {:distrust, closed},
          {closed, {:data, "x"}},
          {closed, {:exit_status, 1}}
        ],
        do: send(server, message)

    assert %{ports: ports, queued: 0} = :sys.get_state(server)
    assert map_size(ports) == 1
  end
end
