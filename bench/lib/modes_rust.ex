defmodule Bench.Modes.Rust do
  @moduledoc "What `Bench.Modes.Nif` does, with Rustler."
  use Rustler, otp_app: :bench, crate: "bench_modes"

  def add(_a, _b), do: :erlang.nif_error(:nif_not_loaded)
  def size(_data), do: :erlang.nif_error(:nif_not_loaded)
  def xor(_data), do: :erlang.nif_error(:nif_not_loaded)
  def one_thread(_ns), do: :erlang.nif_error(:nif_not_loaded)
  def many_threads(_ns), do: :erlang.nif_error(:nif_not_loaded)

  def each(n, f) do
    {call, id} = each_start(n)
    answer(call, id, f)
  end

  defp answer(call, id, f) do
    receive do
      {^id, :call, i} ->
        reply(call, f.(i))
        answer(call, id, f)

      {^id, :done, t} ->
        t
    end
  end

  defp each_start(_n), do: :erlang.nif_error(:nif_not_loaded)
  defp reply(_call, _v), do: :erlang.nif_error(:nif_not_loaded)
end

defmodule Bench.Modes.RustPort do
  @moduledoc """
  What `Bench.Modes.Port` does, with a Rust program and a plain GenServer.

  It has no sandbox, time limit, memory limit or queue limit, which `port: true` does have.
  """
  use GenServer

  def start_link(program), do: GenServer.start_link(__MODULE__, program, name: __MODULE__)

  def add(a, b), do: call({:add, a, b}, nil)
  def size(data), do: call({:size, data}, nil)
  def each(n, f), do: call({:each, n}, f)

  # The function runs in the process that made the call, as Bloodier does it.
  defp call(request, f) do
    ref = Process.monitor(__MODULE__)
    send(__MODULE__, {self(), ref, request})
    answer(ref, f)
  end

  defp answer(ref, f) do
    receive do
      {^ref, {:ok, v}} ->
        Process.demonitor(ref, [:flush])
        v

      {^ref, {:call, i}} ->
        send(__MODULE__, {ref, f.(i)})
        answer(ref, f)

      {:DOWN, ^ref, _, _, reason} ->
        exit(reason)
    end
  end

  @impl true
  def init(program), do: {:ok, Port.open({:spawn_executable, program}, [:binary, packet: 4])}

  @impl true
  def handle_info({from, ref, request}, port) when is_pid(from) do
    Port.command(port, :erlang.term_to_iovec(request))
    serve(from, ref, port)
    {:noreply, port}
  end

  defp serve(from, ref, port) do
    receive do
      {^port, {:data, data}} ->
        reply = :erlang.binary_to_term(data)
        send(from, {ref, reply})

        with {:call, _} <- reply do
          receive do: ({^ref, v} -> Port.command(port, :erlang.term_to_iovec(v)))
          serve(from, ref, port)
        end
    end
  end
end
