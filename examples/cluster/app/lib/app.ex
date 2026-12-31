defmodule App do
  use Application

  def start(_, _) do
    # libcluster finds the Blood node on the network, as it would find an Elixir one.
    strategy =
      case System.get_env("STRATEGY", "gossip") do
        "gossip" -> [strategy: Cluster.Strategy.Gossip]
        "auth" -> [strategy: Cluster.Strategy.AuthenticatedGossip]
        "dns" -> [strategy: Cluster.Strategy.DNSPoll, config: [query: "index.lan", node_basename: "index", polling_interval: 1000]]
        "epmd" -> [strategy: Cluster.Strategy.Epmd, config: [timeout: 1000, hosts: [:"index@index.lan"]]]
      end

    children = [App.Listener, {Cluster.Supervisor, [[app: strategy], [name: App.Cluster]]}]
    Supervisor.start_link(children, strategy: :one_for_one)
  end

  @doc "The Blood nodes that are connected. They are hidden, so `Node.list/0` does not show them."
  def index_nodes, do: for(n <- Node.list(:hidden), "#{n}" =~ ~r/^index@/, do: n)

  def add(node, id, text), do: GenServer.cast({:index, node}, {:add, id, text})
  def find(node, word), do: GenServer.call({:index, node}, {:find, word})
end

defmodule App.Listener do
  @moduledoc "Gets what the Blood node sends by itself."
  use GenServer
  require Logger

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def init(_), do: {:ok, nil}

  def handle_info({:indexed, count}, state) do
    Logger.info("a Blood node says hello, with #{count} documents")
    {:noreply, state}
  end
end
