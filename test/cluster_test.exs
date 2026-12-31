defmodule Bloodier.ClusterTest do
  # This VM and programs written in Blood are nodes of one cluster. Names and ports are shared
  # by the whole machine.
  use ExUnit.Case, async: false

  import Bloodier.Sample, only: [eventually: 1]
  alias Bloodier.{Artifacts, Peer}

  defmodule Desk do
    use GenServer
    def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
    def init(_), do: {:ok, nil}
    # Longer than Blood waits (500 ms), and over before its next call gives up as well.
    def handle_call(:slow, _, s), do: Process.sleep(750) && {:reply, :late, s}
    def handle_call(:die, _, s), do: {:stop, :shutdown, s}
    def handle_call({:double, n}, _, s), do: {:reply, n * 2, s}
  end

  defp name, do: "peer#{System.unique_integer([:positive])}@127.0.0.1"

  # Starts a Blood node with these settings, and waits until it listens. `cookie:` and `epmd_port:`
  # go where Erlang has them.
  defp peer(settings \\ []) do
    {cookie, settings} = Keyword.pop(settings, :cookie, Node.get_cookie())
    {epmd_port, settings} = Keyword.pop(settings, :epmd_port)
    settings = Keyword.merge([name: name(), listen: "127.0.0.1:0"], settings)
    name = settings[:name]
    program = Path.join(Artifacts.native(:bloodier), Peer.__bloodier_program__().file)

    env =
      [{"RELEASE_COOKIE", cookie} | wishes(settings)] ++
        if(epmd_port, do: [{"ERL_EPMD_PORT", epmd_port}], else: [])

    port =
      Port.open({:spawn_executable, program}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        env: for({k, v} <- env, do: {to_charlist(k), to_charlist(v)})
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", "#{pid}"], stderr_to_stdout: true) end)
    text = says(port, "listens on port")
    [_, number] = Regex.run(~r/listens on port (\d+)/, text)

    %{
      node: :"#{name}",
      port: port,
      os_pid: pid,
      number: number,
      server: {:peer, :"#{name}"}
    }
  end

  defp wishes(settings) do
    for {k, v} <- settings, do: {"PEER_" <> String.upcase("#{k}"), "#{v}"}
  end

  defp says(port, text, before \\ "") do
    if before =~ text and String.ends_with?(before, "\n") do
      before
    else
      receive do
        {^port, {:data, more}} -> says(port, text, before <> more)
      after
        10_000 -> flunk("it did not say #{inspect(text)}, only #{inspect(before)}")
      end
    end
  end

  defp up?(node), do: node in Node.list(:connected)
  defp ask(peer, request), do: GenServer.call(peer.server, request)

  # Waits for epmd to know it, and connects.
  defp join(settings \\ []) do
    peer = peer(settings)
    assert eventually(fn -> Node.connect(peer.node) end)
    peer
  end

  test "Elixir calls, casts and sends to a Blood node, and gets messages from it" do
    peer = join()
    assert Node.ping(peer.node) == :pong
    # It takes no part in what only Erlang nodes can do, such as `:global`.
    assert peer.node in Node.list(:hidden)

    terms = [1, -(2 ** 70), 1.5, "é", <<5::3>>, [1 | 2], %{a: {nil, []}}, self(), make_ref()]
    for term <- terms, do: assert(ask(peer, {:echo, term}) == term)
    big = :binary.copy("x", 20_000_000)
    assert ask(peer, {:echo, big}) == big

    GenServer.cast(peer.server, {:send, self(), {:hi, 1}})
    assert_receive {:hi, 1}
    # A pid from there works as any other.
    pid = ask(peer, :pid)
    assert node(pid) == peer.node
    GenServer.cast(pid, {:send, self(), :by_pid})
    assert_receive :by_pid
    assert ask(peer, {:events, self()}) == :ok
    send(pid, :plain)
    assert_receive {:info, :plain}
    Process.exit(pid, :please)
    assert_receive {:exit, :please}
  end

  test "Blood calls a GenServer and functions here" do
    start_supervised!(Desk)
    peer = join()
    assert ask(peer, {:ask, Desk, node(), {:double, 21}}) == 42
    assert {:error, "DistError.Timeout"} = ask(peer, {:ask, Desk, node(), :slow})
    assert {:error, down} = ask(peer, {:ask, Nobody, node(), :hi})
    assert down =~ "noproc"
    assert {:error, down} = ask(peer, {:ask, Desk, :far@away, :hi})
    assert down =~ "NotConnected"
    assert {:rpc, node(), String, :upcase, ["abc"]} |> then(&ask(peer, &1)) == "ABC"
    # A late answer is thrown away, and the next call gets its own.
    assert ask(peer, {:ask, Desk, node(), {:double, 4}}) == 8
  end

  test "many calls at once each get their own answer" do
    peer = join()
    calls = Task.async_stream(1..2000, &ask(peer, {:echo, &1}), max_concurrency: 100)
    assert Enum.map(calls, fn {:ok, n} -> n end) == Enum.to_list(1..2000)
  end

  test "each side can monitor and link to processes of the other" do
    peer = join()
    ref = Process.monitor({:brief, peer.node})
    nobody = Process.monitor({:nobody, peer.node})
    assert_receive {:DOWN, ^nobody, _, _, :noproc}
    send({:brief, peer.node}, :end)
    assert_receive {:DOWN, ^ref, _, _, :bye}
    gone = Process.monitor({:brief, peer.node})
    assert_receive {:DOWN, ^gone, _, _, :noproc}

    :ok = ask(peer, {:events, self()})
    {:ok, task} = Task.start(fn -> Process.sleep(:infinity) end)
    ref = ask(peer, {:watch, task})
    assert is_reference(ref)
    Process.exit(task, :enough)
    assert_receive {:down, ^ref, :enough}

    # A link ends with the connection, as between Erlang nodes.
    Process.flag(:trap_exit, true)
    pid = ask(peer, :pid)
    Process.link(pid)
    Process.unlink(pid)
    Process.link(pid)
    ref = Process.monitor(pid)
    System.cmd("kill", ["-9", "#{peer.os_pid}"])
    assert_receive {:EXIT, ^pid, :noconnection}, 2000
    assert_receive {:DOWN, ^ref, _, _, :noconnection}
  end

  test "a node that stops says so to those who watch it" do
    peer = join()
    ref = Process.monitor(peer.server)
    port = peer.port
    assert ask(peer, :stop) == :ok
    assert_receive {:DOWN, ^ref, _, _, _}, 5000
    assert_receive {^port, {:exit_status, 0}}, 5000
    refute up?(peer.node)
  end

  test "Blood dials, and comes back when the connection breaks" do
    peer = peer(connect: node())
    assert eventually(fn -> up?(peer.node) end)
    :ok = ask(peer, {:events, self()})
    assert_receive {:up, up}
    assert up == node()
    assert ask(peer, :nodes) == [node()]
    Node.disconnect(peer.node)
    refute up?(peer.node)
    assert Enum.any?(1..500, fn _ -> Process.sleep(10) && up?(peer.node) end)
    assert_receive {:up, ^up}, 1000
    assert ask(peer, {:echo, 1}) == 1
  end

  test "two Blood nodes talk to each other" do
    a = join()
    b = join(connect: a.node)
    assert eventually(fn -> b.node in ask(a, :nodes) end)
    assert ask(a, {:ask, :peer, b.node, {:echo, :hello}}) == :hello
    assert ask(b, {:ask, :peer, a.node, {:echo, :hello}}) == :hello
    # And each hears when the other is gone.
    :ok = ask(a, {:events, self()})
    # A name of its own needs no connection.
    # This one ends with its first message.
    assert {:error, "DistError.Timeout"} = ask(a, {:ask, :brief, a.node, :hi})
    lost = b.node
    System.cmd("kill", ["-9", "#{b.os_pid}"])
    assert_receive {:gone, ^lost}, 2000
  end

  test "both sides dial at once, and one connection is left that works" do
    for _ <- 1..15 do
      name = name()
      # One name sorts before this VM's, and the other after it. Each side wins once.
      for name <- ["a" <> name, "z" <> name] do
        peer = peer(connect: node(), name: name)
        for _ <- 1..20, do: Node.connect(peer.node)
        assert eventually(fn -> up?(peer.node) end)
        :ok = :net_kernel.monitor_nodes(true, node_type: :all)
        calls = Task.async_stream(1..50, &ask(peer, {:echo, &1}), max_concurrency: 10)
        assert Enum.map(calls, fn {:ok, n} -> n end) == Enum.to_list(1..50)
        refute_receive {:nodedown, _, _}, 30
        :net_kernel.monitor_nodes(false, node_type: :all)
        System.cmd("kill", ["-9", "#{peer.os_pid}"])
      end
    end
  end

  test "a visible node is in Node.list, and leaves :global alone" do
    hidden = join()
    refute hidden.node in Node.list()

    # Whoever dials.
    for peer <- [join(visible: true), peer(visible: true, connect: node())] do
      assert eventually(fn -> peer.node in Node.list() end)
      refute peer.node in Node.list(:hidden)
      assert ask(peer, {:echo, 1}) == 1

      # Names and locks of `:global` work as if it were not there.
      name = {:bloodier, make_ref()}
      assert :global.register_name(name, self()) == :yes
      assert :global.whereis_name(name) == self()
      assert :global.trans({name, self()}, fn -> :done end) == :done
      :global.unregister_name(name)

      # What asks every node gets an answer at once, also about this one.
      assert {_, bad} = GenServer.multi_call(Node.list(), Nobody, :hi, 2000)
      assert peer.node in bad
      assert :rpc.call(peer.node, :erlang, :node, []) == {:badrpc, :notsup}
      assert catch_error(:erpc.call(peer.node, :erlang, :node, [])) == {:erpc, :notsup}
    end
  end

  describe ":pg" do
    defp here(scope, group), do: :pg.get_local_members(scope, group)
    defp far(scope, group), do: Enum.reject(:pg.get_members(scope, group), &(node(&1) == node()))
    defp scope, do: :"scope#{System.unique_integer([:positive])}"

    # How many members the Blood node sees. It sends each a message.
    defp seen(peer, scope, group), do: ask(peer, {:pg, :greet, scope, group})

    for settings <- [[], [visible: true]] do
      test "members of both sides are in one group #{inspect(settings)}" do
        scope = scope()
        start_supervised!(%{id: :pg, start: {:pg, :start_link, [scope]}})
        :ok = :pg.join(scope, :early, self())
        peer = join(unquote(settings))
        assert {:error, why} = ask(peer, {:pg, :join, scope, :g})
        assert why =~ "start_scope"
        assert ask(peer, {:pg, :start, scope, nil}) == :ok
        assert {:error, _} = ask(peer, {:pg, :start, scope, nil})
        assert eventually(fn -> seen(peer, scope, :early) == 1 end)
        assert_receive :hello_group

        # Blood joins, and gets what is sent to the group.
        group = {:any, "term"}
        pid = ask(peer, :pid)
        assert ask(peer, {:pg, :join, scope, group}) == :ok
        assert eventually(fn -> far(scope, group) == [pid] end)
        :ok = ask(peer, {:events, self()})
        for p <- :pg.get_members(scope, group), do: send(p, :to_the_group)
        assert_receive {:info, :to_the_group}

        # Twice is twice, as in Erlang.
        ask(peer, {:pg, :join, scope, group})
        assert eventually(fn -> far(scope, group) == [pid, pid] end)
        ask(peer, {:pg, :leave, scope, group})
        assert eventually(fn -> far(scope, group) == [pid] end)
        ask(peer, {:pg, :leave, scope, group})
        assert eventually(fn -> far(scope, group) == [] end)
        assert ask(peer, {:pg, :leave, scope, group}) == :ok

        # Changes on this side get there too, also when a process ends.
        {:ok, task} = Task.start(fn -> Process.sleep(:infinity) end)
        :ok = :pg.join(scope, group, [task, self()])
        assert eventually(fn -> seen(peer, scope, group) == 2 end)
        Process.exit(task, :kill)
        assert eventually(fn -> seen(peer, scope, group) == 1 end)
        :ok = :pg.leave(scope, group, self())
        assert eventually(fn -> seen(peer, scope, group) == 0 end)

        # And the node takes its members with it.
        ask(peer, {:pg, :join, scope, group})
        assert eventually(fn -> far(scope, group) == [pid] end)
        System.cmd("kill", ["-9", "#{peer.os_pid}"])
        assert eventually(fn -> far(scope, group) == [] end)
        assert here(scope, :early) == [self()]
      end
    end

    # Each function that `:pg` has for users, with Blood on the other side, and what Blood has for it.
    test "every function of :pg, in the default scope and in another" do
      for {scope, call} <- [
            {:pg, fn f, args -> apply(:pg, f, args) end},
            {scope(), nil}
          ] do
        call = call || fn f, args -> apply(:pg, f, [scope | args]) end
        # start_link/0,1 and start/1. Without a supervisor, so that both forms are used.
        start = if scope == :pg, do: &:pg.start_link/0, else: fn -> :pg.start(scope) end
        {:ok, pg} = start.()
        me = self()
        peer = join()
        blood = ask(peer, :pid)
        pg_ask = fn what, x -> ask(peer, {:pg, what, scope, x}) end
        :ok = ask(peer, {:events, me})
        :ok = pg_ask.(:start, nil)
        [a, b] = for _ <- 1..2, do: elem(Task.start(fn -> Process.sleep(:infinity) end), 1)

        # Nobody is there yet: which_groups and which_local_groups, get_members and get_local_members.
        assert call.(:which_groups, []) == []
        assert pg_ask.(:groups, nil) == []
        assert pg_ask.(:members, :g) == []

        # monitor, monitor_scope: the members now, and each change after.
        {one, []} = call.(:monitor, [:g])
        {all, %{}} = call.(:monitor_scope, [])
        {b_one, []} = pg_ask.(:monitor, :g)
        {b_all, %{}} = pg_ask.(:monitor_scope, nil)

        # join with one process and with many.
        assert call.(:join, [:g, a]) == :ok
        assert_receive {^one, :join, :g, [^a]}
        assert_receive {^all, :join, :g, [^a]}
        assert_receive {^b_one, :join, :g, [^a]}, 5000
        assert_receive {^b_all, :join, :g, [^a]}
        assert call.(:join, [:g, [b, b]]) == :ok
        assert_receive {^b_one, :join, :g, [^b, ^b]}
        assert Enum.sort(pg_ask.(:members, :g)) == Enum.sort([a, b, b])

        # What Blood does is told on both sides as well.
        assert pg_ask.(:join, :g) == :ok
        assert_receive {^one, :join, :g, [^blood]}
        assert_receive {^all, :join, :g, [^blood]}
        assert_receive {^b_one, :join, :g, [^blood]}
        assert pg_ask.(:join, "only blood") == :ok
        assert_receive {^all, :join, "only blood", [^blood]}
        assert_receive {^b_all, :join, "only blood", [^blood]}
        refute_received {^one, :join, "only blood", _}
        refute_received {^b_one, :join, "only blood", _}

        # The members and groups of each side, and of both.
        assert Enum.sort(call.(:get_members, [:g])) == Enum.sort([a, b, b, blood])
        assert Enum.sort(pg_ask.(:members, :g)) == Enum.sort([a, b, b, blood])
        assert Enum.sort(call.(:get_local_members, [:g])) == Enum.sort([a, b, b])
        assert pg_ask.(:local_members, :g) == [blood]
        assert Enum.sort(call.(:which_groups, [])) == [:g, "only blood"]
        assert Enum.sort(pg_ask.(:groups, nil)) == [:g, "only blood"]
        assert call.(:which_local_groups, []) == [:g]
        assert Enum.sort(pg_ask.(:local_groups, nil)) == [:g, "only blood"]

        # A monitor that starts now is given what is there.
        {later, members} = pg_ask.(:monitor, :g)
        assert Enum.sort(members) == Enum.sort([a, b, b, blood])
        {later_all, groups} = pg_ask.(:monitor_scope, nil)
        assert %{"only blood" => [^blood], g: [_, _, _, _]} = groups
        assert {_, members} = call.(:monitor, [:g])
        assert length(members) == 4

        # leave with one process and with many, and with one that is not in the group.
        assert call.(:leave, [:g, [a, b]]) == :ok
        assert Enum.sort(collect(b_one, :leave, 2)) == Enum.sort([a, b])
        assert Enum.sort(collect(later, :leave, 2)) == Enum.sort([a, b])
        assert call.(:leave, [:g, a]) == :not_joined
        assert eventually(fn -> Enum.sort(pg_ask.(:members, :g)) == Enum.sort([b, blood]) end)
        assert pg_ask.(:leave, "only blood") == :ok
        assert_receive {^all, :leave, "only blood", [^blood]}
        assert_receive {^b_all, :leave, "only blood", [^blood]}
        assert eventually(fn -> call.(:which_groups, []) == [:g] end)

        # demonitor: nothing more comes, and a second time there is nothing to end.
        assert call.(:demonitor, [one]) == :ok
        # `false` before OTP 29.
        assert call.(:demonitor, [one]) in [false, :ok]
        for ref <- [b_one, later_all], do: assert(pg_ask.(:demonitor, ref))
        refute pg_ask.(:demonitor, b_one)
        assert call.(:join, [:g, a]) == :ok
        assert_receive {^later, :join, :g, [^a]}
        assert_receive {^b_all, :join, :g, [^a]}
        refute_received {^one, :join, :g, [^a]}
        refute_received {^b_one, :join, :g, [^a]}
        refute_received {^later_all, :join, :g, [^a]}

        # Blood hears that all members of this side are gone when the scope ends, and the other way round.
        System.cmd("kill", ["-9", "#{peer.os_pid}"])
        assert_receive {^all, :leave, :g, [^blood]}, 2000
        again = join()
        :ok = ask(again, {:events, me})
        :ok = ask(again, {:pg, :start, scope, nil})
        assert eventually(fn -> length(ask(again, {:pg, :members, scope, :g})) == 2 end)
        {ref, _} = ask(again, {:pg, :monitor, scope, :g})
        GenServer.stop(pg)
        assert Enum.sort(collect(ref, :leave, 2)) == Enum.sort([a, b])
        assert ask(again, {:pg, :groups, scope, nil}) == []
        for p <- [a, b], do: Process.exit(p, :kill)
        System.cmd("kill", ["-9", "#{again.os_pid}"])
      end
    end

    # OTP 26 tells of many processes in one message, or in several.
    defp collect(_, _, 0), do: []

    defp collect(ref, what, count) do
      assert_receive {^ref, ^what, _, pids}, 2000
      pids ++ collect(ref, what, count - length(pids))
    end

    test "without the scope, Blood says what to do" do
      peer = join()

      for what <-
            [:join, :leave, :members, :local_members, :groups, :local_groups, :monitor] ++
              [:monitor_scope] do
        assert {:error, why} = ask(peer, {:pg, what, :nowhere, :g})
        assert why =~ "start_scope"
      end

      assert {:error, _} = ask(peer, {:pg, :demonitor, :nowhere, make_ref()})
    end

    test "a scope that starts late or again is found, and one that ended is forgotten" do
      scope = scope()
      peer = join()
      ask(peer, {:pg, :start, scope, nil})
      ask(peer, {:pg, :join, scope, :g})
      pid = ask(peer, :pid)

      for _ <- 1..2 do
        pg = start_supervised!(%{id: :pg, start: {:pg, :start_link, [scope]}})
        :ok = :pg.join(scope, :g, self())
        assert Enum.any?(1..400, fn _ -> Process.sleep(10) && far(scope, :g) == [pid] end)
        assert eventually(fn -> seen(peer, scope, :g) == 2 end)
        # Nothing that Blood sent has upset it.
        assert Process.whereis(scope) == pg
        stop_supervised!(:pg)
        assert eventually(fn -> seen(peer, scope, :g) == 1 end)
      end
    end

    test "two Blood nodes share groups, and a member that ends leaves" do
      a = join()
      b = join(connect: a.node)
      assert eventually(fn -> b.node in ask(a, :nodes) end)
      for p <- [a, b], do: ask(p, {:pg, :start, :blood, nil})
      for p <- [a, b], do: ask(p, {:pg, :join, :blood, :g})
      for p <- [a, b], do: assert(eventually(fn -> seen(p, :blood, :g) == 2 end))
      ask(b, {:pg, :leave, :blood, :g})
      assert eventually(fn -> seen(a, :blood, :g) == 1 end)
      ask(b, :stop)
      assert eventually(fn -> seen(a, :blood, :g) == 1 end)
    end

    test "many changes at once end the same on both sides" do
      scope = scope()
      start_supervised!(%{id: :pg, start: {:pg, :start_link, [scope]}})
      peer = join()
      ask(peer, {:pg, :start, scope, nil})

      1..300
      |> Task.async_stream(fn n ->
        ask(peer, {:pg, :join, scope, rem(n, 7)})
        if rem(n, 3) == 0, do: ask(peer, {:pg, :leave, scope, rem(n, 7)})
      end)
      |> Stream.run()

      # Each group has as many as were put in and not taken out.
      for g <- 0..6 do
        left = Enum.count(1..300, &(rem(&1, 7) == g and rem(&1, 3) != 0))
        assert eventually(fn -> length(far(scope, g)) == left end)
        assert seen(peer, scope, g) == left
      end
    end
  end

  test "a node that was killed can come back under its name at once" do
    peer = join()
    System.cmd("kill", ["-9", "#{peer.os_pid}"])
    again = join(name: "#{peer.node}")

    # A Blood node is up in a millisecond, and this VM can take longer to see that the old one
    # is gone. Until then a call goes to that one, and is lost.
    answers? = fn ->
      try do
        Node.connect(again.node) && ask(again, {:echo, 1}) == 1
      catch
        :exit, _ -> false
      end
    end

    assert eventually(answers?)
    assert again.os_pid != peer.os_pid
  end

  test "another cookie does not get in, on either side" do
    peer = peer(connect: node(), cookie: "wrong")
    says(peer.port, "another cookie")
    refute Node.connect(peer.node)
    refute up?(peer.node)
  end

  test "mistakes in the settings are explained" do
    cookie = [{"RELEASE_COOKIE", "c"}]

    for {settings, env, text} <- [
          {[name: "x"], cookie, "name@host"},
          {[listen: "here"], cookie, "IP:PORT"},
          {[connect: "x"], cookie, "name@host"},
          {[max_nodes: 0], cookie, "above 0"},
          {[gossip_to: "x"], cookie, "IP:PORT"},
          {[], [{"ERL_EPMD_PORT", "x"} | cookie], "ERL_EPMD_PORT"},
          {[], [{"HOME", "/none"}], "there is no cookie"}
        ] do
      env = wishes(Keyword.merge([name: "a@b"], settings)) ++ env
      assert {out, 1} = Peer.run([], stderr: :merge, env: env, timeout: 10_000)
      assert out =~ text
    end
  end

  describe "libcluster" do
    # Runs a strategy in this VM, as an application would.
    defp topology(strategy, config) do
      topologies = [test: [strategy: strategy, config: config]]
      start_supervised!({Cluster.Supervisor, [topologies, [name: __MODULE__.Cluster]]})
    end

    defp joins(peer) do
      assert Enum.any?(1..800, fn _ -> Process.sleep(10) && up?(peer.node) end)
      assert ask(peer, {:echo, :there}) == :there
    end

    defp known(peer) do
      [name, _] = String.split("#{peer.node}", "@")

      assert eventually(fn ->
               {:ok, names} = :erl_epmd.names(~c"127.0.0.1")
               List.keymember?(names, to_charlist(name), 0)
             end)
    end

    test "Epmd" do
      known(peer = peer())
      topology(Cluster.Strategy.Epmd, hosts: [peer.node])
      joins(peer)
    end

    test "LocalEpmd" do
      known(peer = peer())
      topology(Cluster.Strategy.LocalEpmd, [])
      joins(peer)
    end

    test "DNSPoll, which also lets go of nodes that DNS no longer has" do
      known(peer = peer())
      [base, _] = String.split("#{peer.node}", "@")
      {:ok, dns} = Agent.start_link(fn -> [{127, 0, 0, 1}] end)

      topology(Cluster.Strategy.DNSPoll,
        polling_interval: 50,
        query: "peers.internal",
        node_basename: base,
        resolver: fn _ -> Agent.get(dns, & &1) end
      )

      joins(peer)
      Agent.update(dns, fn _ -> [] end)
      assert eventually(fn -> not up?(peer.node) end)
    end

    # The packets go over a real network, to a group and a port that only these tests use.
    for {strategy, config, settings} <- [
          {Cluster.Strategy.Gossip, [], [gossip: :open]},
          {Cluster.Strategy.Gossip, [secret: "s3cret"], [gossip: :secret, secret: "s3cret"]},
          {Cluster.Strategy.AuthenticatedGossip, [secret: "s3cret"],
           [gossip: :authenticated, secret: "s3cret"]},
          {Cluster.Strategy.AuthenticatedGossip, [], [gossip: :authenticated]}
        ] do
      @tag :gossip
      test "#{inspect(strategy)} with #{inspect(config)}, heard by Elixir and by Blood" do
        port = Enum.random(20_000..40_000)
        config = [port: port, multicast_addr: "233.252.1.33"] ++ unquote(config)

        # Elixir hears a Blood node. It has the port, so this node only sends.
        topology(unquote(strategy), config)
        joins(peer([gossip_to: "233.252.1.33:#{port}"] ++ unquote(settings)))
        stop_supervised!(Cluster.Supervisor)

        # Blood hears libcluster, which here connects to nobody itself. Two programs of one
        # machine cannot share a port, so what libcluster sends is carried over to another.
        other = port + 1
        blood = peer([gossip_to: "233.252.1.33:#{other}"] ++ unquote(settings))
        carry(port, other)

        spec =
          {Cluster.Supervisor,
           [
             [
               test: [
                 strategy: unquote(strategy),
                 config: config,
                 connect: {__MODULE__, :ignore, []}
               ]
             ],
             [name: __MODULE__.Cluster]
           ]}

        start_supervised!(spec)
        joins(blood)
      end
    end
  end

  def ignore(_), do: true

  defp carry(from, to) do
    start_supervised!(
      {Task,
       fn ->
         group = [add_membership: {{233, 252, 1, 33}, {0, 0, 0, 0}}]
         {:ok, socket} = :gen_udp.open(from, [:binary, reuseaddr: true, reuseport: true] ++ group)
         forward(socket, to)
       end}
    )
  end

  defp forward(socket, to) do
    receive do
      {:udp, ^socket, _, _, packet} -> :gen_udp.send(socket, {127, 0, 0, 1}, to, packet)
    end

    forward(socket, to)
  end

  test "where no epmd runs, the node takes its place" do
    port = "#{Enum.random(41_000..49_000)}"
    a = peer(epmd_port: port)

    names = fn ->
      {out, _} = System.cmd("epmd", ["-names"], env: [{"ERL_EPMD_PORT", port}])
      out
    end

    [short_a, _] = String.split("#{a.node}", "@")
    assert eventually(fn -> names.() =~ "name #{short_a} at port #{a.number}" end)

    # It serves others: a second Blood node, and an Erlang VM that finds both.
    b = peer(connect: a.node, epmd_port: port)
    [short_b, _] = String.split("#{b.node}", "@")
    assert eventually(fn -> names.() =~ "name #{short_b} at port #{b.number}" end)

    code = """
    pongs = for n <- [:"#{a.node}", :"#{b.node}"], do: Node.ping(n)
    nodes = fn -> GenServer.call({:peer, :"#{a.node}"}, :nodes) end
    # The second dials the first in its own time.
    Enum.any?(1..100, fn _ -> :"#{b.node}" in nodes.() or Process.sleep(50) != :ok end)
    IO.inspect({pongs, nodes.()})
    """

    args = ["--name", "vm#{port}@127.0.0.1", "--cookie", "#{Node.get_cookie()}", "-e", code]
    {out, 0} = System.cmd("elixir", args, env: [{"ERL_EPMD_PORT", port}], stderr_to_stdout: true)
    assert out =~ "[:pong, :pong]"
    assert out =~ "#{b.node}"
    # The VM has left, and so has its name.
    assert eventually(fn -> not (names.() =~ "vm#{port}") end)
    # When the first one ends, another takes over.
    System.cmd("kill", ["-9", "#{a.os_pid}"])
    assert Enum.any?(1..60, fn _ -> Process.sleep(100) && names.() =~ "name #{short_b}" end)
  end
end
