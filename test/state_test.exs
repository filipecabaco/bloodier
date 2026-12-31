defmodule Bloodier.StateTest do
  use ExUnit.Case, async: true

  alias Bloodier.{Keeper, PortError, Sample}

  defp started!(opts \\ []), do: start_supervised!({Keeper, [start: ["a b a", 1]] ++ opts})

  test "the state is made once, and stays between calls" do
    started!()
    assert Keeper.count("a") == 2
    assert Keeper.add("a") == 3
    assert Keeper.add("new") == 1
    assert [Keeper.count("a"), Keeper.count("new"), Keeper.count("z")] == [3, 1, 0]
    assert Keeper.twice(4) == 8
    refute function_exported?(Keeper, :start, 2)
    refute function_exported?(Keeper, :count, 2)
  end

  test "a process that is replaced makes its state again" do
    started!()
    assert Keeper.add("a") == 3
    error = assert_raise Bloodier.TrapError, fn -> Keeper.at([1], 9) end
    assert Exception.message(error) =~ "Bloodier.Keeper.at/2 trapped: bounds_check"
    assert Keeper.count("a") == 2
  end

  test "errors count the arguments Elixir gave" do
    started!()
    error = assert_raise Bloodier.ArgumentError, fn -> Keeper.at([1, :b], 0) end
    assert %{index: 1, arity: 2, value: [1, :b]} = error
    assert Exception.message(error) =~ "argument 1 (xs) is not valid\n  at: xs[1]"
    error = assert_raise Bloodier.ArgumentError, fn -> Keeper.each(1) end
    assert %{index: 1, arity: 1} = error
  end

  test "functions of Elixir can be called while the state is in use" do
    started!()
    assert Keeper.each(fn _, n -> n * 10 end) == 30
    error = assert_raise Bloodier.ArgumentError, fn -> Keeper.each(fn _, _ -> -1 end) end
    assert %{returned: true, index: 1, value: -1} = error
    assert_raise RuntimeError, "no", fn -> Keeper.each(fn _, _ -> raise "no" end) end
    assert Keeper.count("a") == 2
  end

  test "a state that cannot be made is explained to every caller" do
    for {args, why} <- [
          {["", 1], "could not be made: :empty"},
          {["a", 0], "division_by_zero"},
          {["a", -1], "argument 2 (times) is not valid"}
        ] do
      start_supervised!({Keeper, start: args})
      error = assert_raise PortError, fn -> Keeper.count("a") end
      assert Exception.message(error) =~ why
      stop_supervised!(Keeper)
    end
  end

  test "what cannot work is refused when the module starts" do
    for {opts, why} <- [
          {[], ~r/start: \[text, times\]/},
          {[start: ["a", 1], size: 2], ~r/Use `size: 1`/}
        ] do
      assert_raise ArgumentError, why, fn -> Bloodier.Port.start_link(Keeper, opts) end
    end
  end

  test "a state that is only read can be held by many processes" do
    blood = """
    pub struct S { n: u64 }
    pub fn start(n: u64) -> S { S { n } }
    pub fn get(s: S) -> u64 { s.n }
    pub fn wait(s: S, f: || -> ()) -> u64 { f(); s.n }
    """

    module = Sample.compile("Bloodier.StateTest.Many", "port: [size: 4], state: :S", blood)
    start_supervised!({module, start: [7]})
    me = self()

    # Each call waits inside its function until all four are there.
    inside = fn ->
      send(me, :in)
      receive do: (:go -> :ok)
    end

    tasks = for _ <- 1..4, do: Task.async(fn -> module.wait(inside) end)
    for _ <- 1..4, do: assert_receive(:in, 5_000)
    for %{pid: pid} <- tasks, do: send(pid, :go)
    assert Task.await_many(tasks) == [7, 7, 7, 7]
    assert module.get() == 7
  end
end
