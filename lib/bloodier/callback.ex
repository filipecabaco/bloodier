defmodule Bloodier.Callback do
  @moduledoc false
  # Calls from Blood back into Elixir. The functions run in the process that made the
  # call, which waits for the result and answers in between.

  @doc """
  Splits the functions off `args`, since they stay in this process. `callbacks` lists
  the position and arity of each.
  """
  def split!(module, name, args, callbacks) do
    for {at, arity} <- callbacks, not is_function(Enum.at(args, at), arity) do
      raise Bloodier.ArgumentError,
        module: module,
        function: name,
        arity: length(args),
        index: at + 1,
        value: Enum.at(args, at)
    end

    funs = Map.new(callbacks, fn {at, _} -> {at, Enum.at(args, at)} end)
    {Enum.with_index(args, fn arg, at -> if is_map_key(funs, at), do: nil, else: arg end), funs}
  end

  @doc "Runs one function. If it raises, `give_up` stops the Blood code first."
  def run(funs, at, args, give_up) do
    apply(Map.fetch!(funs, at), args)
  catch
    kind, reason ->
      give_up.()
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc "Calls a NIF whose Blood code runs on a thread of its own."
  def call(module, name, args, callbacks) do
    {sent, funs} = split!(module, name, args, callbacks)
    ref = make_ref()
    task = apply(module, start(name), sent ++ [ref])
    serve(module, task, ref, funs, args, nil)
  end

  @doc "The name of the NIF that starts `name`."
  def start(name), do: :"__start_#{name}__"

  defp serve(module, task, ref, funs, args, last) do
    receive do
      {^ref, {:callback, at, given}} ->
        give_up = fn ->
          module.__bloodier_reply__(task)
          # It stops at once, and says so. That message must not stay behind.
          receive do: ({^ref, _} -> :ok)
        end

        value = run(funs, at, given, give_up)
        module.__bloodier_reply__(task, value)
        serve(module, task, ref, funs, args, value)

      {^ref, {:ok, result}} ->
        result

      {^ref, {:raised, error}} ->
        fail(error, args, last)
    end
  end

  @doc "Raises an error that came without the value it is about."
  def fail(%Bloodier.ArgumentError{returned: true} = e, _, last), do: raise(%{e | value: last})

  def fail(%Bloodier.ArgumentError{index: i} = e, args, _),
    do: raise(%{e | value: Enum.at(args, i - 1)})

  def fail(%{__exception__: true} = e, _, _), do: raise(e)
end
