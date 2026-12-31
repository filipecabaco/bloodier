defmodule Bloodier.RefsTest do
  use ExUnit.Case, async: true

  alias Bloodier.Refs, as: R
  alias Bloodier.Sample

  defp compile(name, opts, blood), do: Sample.compile("Bloodier.RefsTest.#{name}", opts, blood)

  test "a value stays in Blood between calls" do
    t = R.table()
    assert is_reference(t)
    assert R.put(t, "a", 1) == :ok
    assert R.get(t, "a") == {:ok, 1}
    assert R.get(t, "b") == {:error, :missing}
    assert R.add(t, "a", 2) == {:ok, 3}
    assert R.add(t, "a", -1) == {:error, {:negative, -1}}
    assert R.size(t) == 1
  end

  test "a function that can fail returns a tagged reference" do
    assert {:ok, w} = R.words("one three five", 4)
    assert R.count(w) == 2
    assert R.nth(w, 0) == "three"
    assert R.words("x", 101) == {:error, :missing}
  end

  test "a value that is only read can be passed twice" do
    {:ok, w} = R.words("a b c", 1)
    assert R.both(w, w, "-") == {6, "-"}
  end

  test "many processes read one value at once" do
    {:ok, w} = R.words("one three five", 1)
    expected = R.slow(w, 100_000)

    1..32
    |> Task.async_stream(fn _ -> assert R.slow(w, 100_000) == expected end, max_concurrency: 32)
    |> Enum.each(&assert {:ok, _} = &1)
  end

  test "changes from many processes are never lost" do
    t = R.table()

    1..16
    |> Task.async_stream(fn _ -> for _ <- 1..1000, do: {:ok, _} = R.add(t, "n", 1) end)
    |> Stream.run()

    assert R.get(t, "n") == {:ok, 16_000}
  end

  test "calls that lock two values in opposite orders do not wait forever" do
    {a, b} = {R.table(), R.table()}
    R.put(a, "a", 1)
    R.put(b, "b", 1)

    1..16
    |> Task.async_stream(
      fn i ->
        {x, y} = if rem(i, 2) == 0, do: {a, b}, else: {b, a}
        for _ <- 1..2000, do: R.merge(x, y)
      end,
      max_concurrency: 16
    )
    |> Stream.run()

    assert {R.size(a), R.size(b)} == {2, 2}
  end

  test "waiting for a value does not keep a scheduler from other processes" do
    module =
      compile("Held", "refs: [:Box], nifs: [hold: [schedule: :dirty_cpu]]", """
      pub struct Box { n: u64 }
      pub fn new() -> Box { Box { n: 1 } }
      pub fn get(b: Box) -> u64 { b.n }
      pub fn hold(mut b: Box, rounds: u64) {
          for i in 0..rounds { b.n = (b.n ^ (b.n >> 7)).wrapping_mul(6364136223846793005).wrapping_add(i) }
      }
      """)

    box = module.new()
    holder = Task.async(fn -> module.hold(box, 400_000_000) end)
    Process.sleep(20)

    waiting =
      for _ <- 1..(2 * System.schedulers_online()), do: Task.async(fn -> module.get(box) end)

    # Only what is measured while the value is held says anything.
    late =
      Stream.repeatedly(fn -> :timer.tc(fn -> Process.sleep(1) end) end)
      |> Stream.take_while(fn _ -> Process.alive?(holder.pid) end)
      |> Enum.map(&elem(&1, 0))

    assert length(late) > 10, "the value was not held long enough to tell"
    # A scheduler that is held delays most of them. One alone can be the machine.
    assert late |> Enum.sort() |> Enum.at(div(length(late), 2)) < 20_000
    assert Task.await(holder, 30_000) == :ok
    assert [_] = waiting |> Task.await_many(30_000) |> Enum.uniq()
  end

  test "a NIF that holds a scheduler too long is reported, once" do
    # It goes to the standard error of the VM, so this takes a VM of its own.
    code = """
    text = String.duplicate("a ", 2_000_000)
    for _ <- 1..6, do: {:ok, _} = Bloodier.Refs.words(text, 1)
    """

    ebin = Mix.Project.compile_path()
    {out, 0} = System.cmd("elixir", ["-pa", ebin, "-e", code], stderr_to_stdout: true)
    assert [_, _] = String.split(out, "Bloodier.Refs.words/2 took")
    assert out =~ "nifs: [words: [schedule: :dirty_cpu]]"
  end

  test "a value that can change cannot be passed twice in one call" do
    t = R.table()
    error = assert_raise Bloodier.ArgumentError, fn -> R.merge(t, t) end
    assert %{function: :merge, index: 2, value: ^t} = error
    assert Exception.message(error) =~ "not one passed earlier in this call"
    # The refused call kept no lock.
    assert R.merge(t, R.table()) == 0
  end

  test "anything but a reference of the right type is refused" do
    {:ok, w} = R.words("a", 1)

    for wrong <- [w, make_ref(), 5, nil] do
      error = assert_raise Bloodier.ArgumentError, fn -> R.size(wrong) end
      assert Exception.message(error) =~ "expected: a Table reference"
    end
  end

  test "a trap while reading leaves the value usable" do
    {:ok, w} = R.words("a b", 1)
    assert %{reason: :bounds_check} = assert_raise(Bloodier.TrapError, fn -> R.nth(w, 9) end)
    assert R.nth(w, 1) == "b"
  end

  test "a trap while changing a value blocks the values it had locked" do
    {t, other} = {R.table(), R.table()}
    assert_raise Bloodier.TrapError, fn -> R.wreck(t, 0) end

    error =
      fn -> assert_raise Bloodier.TrapError, fn -> R.size(t) end end
      |> Task.async()
      |> Task.await()

    assert Exception.message(error) =~ "fix: an earlier call trapped"
    assert R.size(other) == 0

    # Locked by the call that trapped, so `other` is lost too, but no call ever hangs.
    assert_raise Bloodier.TrapError, fn -> R.merge(other, t) end
    assert_raise Bloodier.TrapError, fn -> R.size(other) end
    assert R.merge(R.table(), R.table()) == 0
  end

  test "values are freed, and there is room for many" do
    module =
      compile("Many", "refs: [:N]", """
      pub struct N { n: i64, bulk: Vec<u8> }
      pub fn new(n: i64, size: u64) -> N { N { n: n, bulk: Vec.filled<u8>(size, 1) } }
      pub fn list(n: i64) -> Vec<N> { [new(i, 0) for i in 0..n] }
      pub fn get(n: N) -> i64 { n.n }
      pub fn sum(ns: [bloodier.Ref<N>]) -> i64 {
          let t: i64 = 0
          for n in ns { t += n.with { v => v.n } }
          t
      }
      """)

    # Four times what fits in as many Blood boxes, from several processes at once.
    lists =
      1..4
      |> Task.async_stream(fn _ -> module.list(65_536) end, timeout: :infinity)
      |> Enum.map(&elem(&1, 1))

    for list <- lists, do: assert(module.sum(list) == div(65_536 * 65_535, 2))
    assert module.get(List.last(hd(lists))) == 65_535

    # 4 GB in all, so this only stays small if the values are freed.
    before = resident()

    for _ <- 1..16 do
      fn -> for n <- 1..256, do: ^n = module.get(module.new(n, 1_000_000)) end
      |> Task.async()
      |> Task.await(:infinity)
    end

    assert Sample.eventually(fn -> resident() - before < 1_000_000 end)
  end

  defp resident do
    {kb, 0} = System.cmd("ps", ["-o", "rss=", "-p", System.pid()])
    kb |> String.trim() |> String.to_integer()
  end

  test "references travel inside other values" do
    words = R.split("a b\nc d e\nf")
    assert [2, 3, 1] = Enum.map(words, &R.count/1)
    assert R.nth(R.longest(words), 2) == "e"
    assert R.longest([]) == nil

    assert %{env: "x", table: t, more: %{"a" => a, "b" => b}, pair: {7, p}} = R.shelf("x")
    assert Enum.map([t, a, b, p], &R.size/1) == [0, 0, 0, 0]

    assert {:ok, :nothing} = R.found(0)
    assert {:ok, {:one, one}} = R.found(1)
    assert {:ok, {:many, %{left: left, right: nil}}} = R.found(2)
    assert {:error, "too many"} = R.found(3)
    assert R.size(one) + R.size(left) == 0
  end

  test "references inside other values can be changed" do
    {a, b} = {R.table(), R.table()}
    order = &%{to: &1, key: "k", by: &2}
    # The same one twice is fine here, since each is locked in turn.
    assert R.apply([order.(a, 1), order.(b, 2), order.(a, 3)]) == {:ok, 7}
    assert R.apply([order.(a, 1), order.(b, -2)]) == {:error, {:negative, -2}}
    assert {R.get(a, "k"), R.get(b, "k")} == {{:ok, 5}, {:ok, 2}}
    assert R.sizes(%{"a" => a, "b" => b, "c" => R.table()}) == %{"a" => 1, "b" => 1, "c" => 0}
    into = R.table()
    assert R.onto(into, [a, b]) == :ok
    assert R.get(into, "k") == {:ok, 2}
  end

  test "changing a value while it is being changed traps, and does not hang" do
    t = R.table()
    assert %{reason: reason} = assert_raise(Bloodier.TrapError, fn -> R.onto(t, [t]) end)
    assert reason in [:deadlock, :requires_violation]
    assert R.size(R.table()) == 0
  end

  test "a wrong reference inside another value is found" do
    {:ok, w} = R.words("a", 1)
    error = assert_raise Bloodier.ArgumentError, fn -> R.longest([w, R.table()]) end
    assert %{index: 1} = error
    assert Exception.message(error) =~ "Words reference"
    error = assert_raise Bloodier.ArgumentError, fn -> R.sizes(%{"a" => 5}) end
    assert Exception.message(error) =~ ~s(["a"])
  end

  test "a kept handle does not reach a value that is gone" do
    module =
      compile("Kept", "refs: [:N, :Box]", """
      pub struct N { n: i64 }
      pub struct Box { inside: bloodier.Ref<N> }
      pub fn new(n: i64) -> N { N { n: n } }
      pub fn box(move r: bloodier.Ref<N>) -> Box { Box { inside: r } }
      pub fn peek(b: Box) -> i64 { b.inside.with { v => v.n } }
      """)

    n = module.new(4)
    box = module.box(n)
    assert module.peek(box) == 4
    assert module.new(1) != n
    box = fn -> module.box(module.new(5)) end |> Task.async() |> Task.await()

    error =
      Sample.eventually(fn ->
        try do
          module.peek(box) && nil
        rescue
          e in Bloodier.TrapError -> e
        end
      end)

    assert Exception.message(error) =~ "Use it only during that call"
  end

  test "a reference from before a recompile is refused, then freed" do
    source =
      &"pub struct N { n: i64 }\npub fn new() -> N { N { n: #{&1} } }\npub fn get(n: N) -> i64 { n.n }"

    module = compile("Stale", "refs: [:N]", source.(1))
    old = module.new()
    assert module.get(old) == 1
    :code.purge(module)
    compile("Stale", "refs: [:N]", source.(2))
    assert module.get(module.new()) == 2
    error = assert_raise Bloodier.ArgumentError, fn -> module.get(old) end
    assert Exception.message(error) =~ "since it was last compiled"
    :erlang.garbage_collect()
  end

  test "a type from a package can be kept" do
    module =
      compile("Pattern", "deps: [\"regex\"], refs: [\"regex.Matcher\"]", """
      pub fn pattern(p: str) -> regex.Matcher fails { regex.Refused } {
          regex.Matcher.compile(p, regex.CompileOptions {})?
      }
      pub fn count(m: regex.Matcher, text: [u8]) -> u64 { regex.find_all_bytes(m, text).len() }
      """)

    assert {:ok, digits} = module.pattern("[0-9]+")
    assert module.count(digits, "a1 b22 c333") == 3
    assert {:error, _} = module.pattern("(")
  end

  test "specs say reference()" do
    specs = Map.new(R.__bloodier__().functions, &{&1.name, &1.spec})
    assert specs["table"] == "table() :: reference()"
    assert specs["size"] == "size(reference()) :: non_neg_integer()"
  end

  test "a type that processes cannot share is named, at its line" do
    for {name, type, value} <-
          [
            {"Celled", "std.cell.Cell<i64>", "std.cell.Cell.new(1)"},
            {"Function", "fn(u64) -> u64", "{ x => x + 1 }"}
          ] do
      blood = "pub struct N { f: #{type} }\npub fn n() -> N { N { f: #{value} } }"

      assert %{line: 5, diagnostics: [%{code: :unsupported_ref, message: message, fix: fix}]} =
               Sample.refused("Bloodier.RefsTest.#{name}", "refs: [:N]", blood)

      assert message =~ "N is in `refs:`, but processes cannot share it"
      refute message =~ ~r/T0|ref_/
      assert fix =~ "thread-safe"
    end
  end

  test "two values that change are locked in one call, in any build" do
    module =
      compile("Pair", "refs: [:N]", """
      // #{System.os_time()}
      pub struct N { n: i64 }
      pub fn new(n: i64) -> N { N { n } }
      pub fn move_all(mut from: N, mut to: N) -> i64 { to.n += from.n; from.n = 0; to.n }
      """)

    [a, b] = [module.new(2), module.new(3)]
    assert module.move_all(a, b) == 5
    assert module.move_all(a, b) == 5
    assert_raise Bloodier.ArgumentError, fn -> module.move_all(a, a) end
  end
end
