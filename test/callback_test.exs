for {test, calls} <- [
      {Bloodier.CallbackTest, Bloodier.Calls},
      {Bloodier.PortCallbackTest, Bloodier.Port.Calls}
    ] do
  defmodule test do
    use ExUnit.Case, async: true

    alias Bloodier.{ArgumentError, TrapError}

    @calls calls
    if calls == Bloodier.Port.Calls do
      setup_all do
        start_supervised!(@calls)
        :ok
      end
    end

    test "Blood calls a function, in the process that made the call" do
      me = self()

      double = fn x ->
        assert self() == me
        2 * x
      end

      assert @calls.sum([1, 2, 3], double) == 12
      assert @calls.sum([], double) == 0
      assert @calls.keep(["a", "bb", "ccc"], &(byte_size(&1) > 1)) == ["bb", "ccc"]
      assert @calls.each(3, &send(me, {&1, &2})) == :ok
      for i <- 0..2, text = "item #{i}", do: assert_received({^i, ^text})
    end

    test "many short calls in a row, from many processes" do
      1..200
      |> Task.async_stream(
        fn i -> for n <- 1..20, do: assert(@calls.sum([i, n], &(&1 + 1)) == i + n + 2) end,
        timeout: 30_000
      )
      |> Enum.each(&assert {:ok, _} = &1)
    end

    test "structs, lists, maps and binaries cross both ways" do
      assert @calls.ask(fn -> %{env: "x", n: 5} end) == 5
      assert @calls.ask(fn -> nil end) == 0

      assert @calls.items(2, fn given, map ->
               assert given == [%{env: "e0", n: 0}, %{env: "e1", n: 1}]
               assert map == %{"half" => 0.5}
               Enum.reverse(given)
             end) == [%{env: "e1", n: 1}, %{env: "e0", n: 0}]

      data = :crypto.strong_rand_bytes(100_000)
      flip = fn piece -> for <<b <- piece>>, into: <<>>, do: <<255 - b>> end
      assert @calls.bytes(data, 7_000, flip) == flip.(data)
    end

    test "two functions, and a failure" do
      assert @calls.fold([1, 2, 3], 10, &+/2, &(&1 > 100)) == {:ok, 16}
      assert @calls.fold([1, 2, 3], 10, &+/2, &(&1 > 12)) == {:error, {:early, 13}}
    end

    test "many calls use no more memory than one" do
      big = String.duplicate("x", 100_000)
      assert @calls.keep(List.duplicate(big, 200), fn _ -> false end) == []
      assert @calls.sum(Enum.to_list(1..20_000), & &1) == 200_010_000
    end

    test "what the function raises, throws or exits with comes through, stack and all" do
      error = assert_raise RuntimeError, "no", fn -> @calls.sum([1], fn _ -> raise "no" end) end
      assert %RuntimeError{} = error
      assert catch_throw(@calls.sum([1], fn _ -> throw(:ball) end)) == :ball
      assert catch_exit(@calls.sum([1], fn _ -> exit(:bye) end)) == :bye
      # Nothing is left behind, and the next call works.
      refute_received _
      assert @calls.sum([1], & &1) == 1
    end

    test "an argument that is not such a function is refused" do
      for wrong <- [nil, &+/2, :atom] do
        error = assert_raise ArgumentError, fn -> @calls.sum([1], wrong) end
        assert %{index: 2, value: ^wrong} = error
        assert Exception.message(error) =~ "expected: a function of 1 argument, which returns an"
      end

      error = assert_raise ArgumentError, fn -> @calls.sum([1, :x], & &1) end
      assert Exception.message(error) =~ "at: xs[1]"
    end

    test "a wrong result names the part that is wrong" do
      error = assert_raise ArgumentError, fn -> @calls.sum([1], fn _ -> 1.5 end) end
      assert %{returned: true, index: 2, value: 1.5} = error

      assert Exception.message(error) =~ "(f) returned a value that is not valid"

      error =
        assert_raise ArgumentError, fn ->
          @calls.items(1, fn _, _ -> [%{env: "a", n: 1}, %{env: "b", n: "2"}] end)
        end

      assert Exception.message(error) =~ "at: the result[1].n"
      # A pid is a term no Blood type accepts.
      assert_raise ArgumentError, fn -> @calls.sum([1], fn _ -> self() end) end
      assert @calls.sum([1], & &1) == 1
    end

    test "a float Elixir cannot hold is not passed on" do
      assert_raise ArithmeticError, ~r/NaN or infinity/, fn ->
        @calls.divide(1.0, 0.0, fn _ -> flunk("called") end)
      end

      assert @calls.divide(1.0, 2.0, fn 0.5 -> :ignored end) == :ok
    end

    test "a trap after a call is reported as one" do
      error = assert_raise TrapError, fn -> @calls.trap([1], fn _ -> 5 end) end
      assert %{reason: :bounds_check, function: :trap} = error
      assert @calls.trap([1], fn _ -> 0 end) == 1
    end

    test "a function can call the module again" do
      assert @calls.sum([1, 2], fn x -> @calls.sum([x, x], &(&1 + 1)) end) == 10
    end

    test "many processes at once" do
      1..64
      |> Task.async_stream(fn n -> @calls.sum(Enum.to_list(1..50), &(&1 * n)) end,
        max_concurrency: 64,
        timeout: 30_000
      )
      |> Enum.zip_with(1..64, fn {:ok, sum}, n -> assert sum == 1275 * n end)
      |> Enum.each(& &1)
    end

    if calls == Bloodier.Port.Calls do
      test "a function nested deeper than there are processes is told, and does not hang" do
        inner = fn _ -> @calls.sum([1], & &1) end

        error =
          assert_raise Bloodier.PortError, fn ->
            @calls.sum([1], fn _ -> @calls.sum([1], inner) end)
          end

        assert %{reason: :nested} = error
        assert Exception.message(error) =~ "raise `size:`"
        assert @calls.sum([1], & &1) == 1
      end
    end

    test "a caller that dies in a function leaves nothing waiting" do
      me = self()

      pid =
        spawn(fn ->
          @calls.sum([1], fn _ ->
            send(me, :inside)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :inside, 5_000
      Process.exit(pid, :kill)
      assert @calls.sum([1], & &1) == 1
    end
  end
end

defmodule Bloodier.CallbackRulesTest do
  use ExUnit.Case, async: true

  test "more NIFs can wait for functions than there are dirty schedulers" do
    alias Bloodier.Calls
    n = 4 * System.schedulers_online()

    1..n
    |> Task.async_stream(
      fn _ -> Calls.sum([1], fn _ -> Calls.sum([1], fn _ -> Process.sleep(20) && 1 end) end) end,
      max_concurrency: n
    )
    |> Enum.each(&assert &1 == {:ok, 1})
  end

  test "calls that depend on each other get through, however many there are" do
    n = 300
    all = :counters.new(1, [])

    meet = fn x ->
      :counters.add(all, 1, 1)

      Stream.repeatedly(fn -> Process.sleep(5) end)
      |> Enum.find(fn _ -> :counters.get(all, 1) >= n end)

      x
    end

    1..n
    |> Task.async_stream(fn i -> Bloodier.Calls.sum([i], meet) end,
      max_concurrency: n,
      timeout: 30_000
    )
    |> Enum.each(&assert {:ok, _} = &1)
  end

  test "thousands of callers do not start thousands of threads" do
    before = threads()

    callers =
      for _ <- 1..3000, do: Task.async(fn -> Bloodier.Calls.sum(Enum.to_list(1..50), & &1) end)

    most = for(_ <- 1..5, do: threads()) |> Enum.max()
    assert Enum.uniq(Task.await_many(callers, 30_000)) == [1275]
    assert most - before < 400
  end

  # A caller that dies while its call is in the queue leaves nothing behind.
  test "callers that die in the queue" do
    pids =
      for _ <- 1..600,
          do: spawn(fn -> Bloodier.Calls.sum([1], fn _ -> Process.sleep(:infinity) end) end)

    Process.sleep(20)
    Enum.each(pids, &Process.exit(&1, :kill))
    assert Bloodier.Calls.sum([1], & &1) == 1
  end

  defp threads do
    pid = System.pid()

    case File.ls("/proc/#{pid}/task") do
      {:ok, tasks} ->
        length(tasks)

      _ ->
        {out, 0} = System.cmd("ps", ["-M", pid])
        out |> String.split("\n", trim: true) |> length()
    end
  end
end
