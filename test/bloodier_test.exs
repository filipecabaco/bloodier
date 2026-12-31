defmodule BloodierTest do
  use ExUnit.Case, async: true
  use Bloodier.Test, module: Bloodier.Kitchen

  alias Bloodier.Kitchen, as: K
  alias Bloodier.Kitchen.Point

  test "numbers" do
    assert K.add(2, -5) == -3
    assert K.half(3.0) == 1.5
    assert K.at([1, 18_446_744_073_709_551_615], 1) == 18_446_744_073_709_551_615
  end

  test "strings, binaries and booleans" do
    assert K.greet("José") == "hello, José"
    assert K.greet("") == "hello, "
    assert K.reverse(<<1, 0, 255>>) == <<255, 0, 1>>
    assert K.reverse("") == ""
    assert K.negate(true) == false
  end

  test "tuples, lists and maps" do
    assert K.swap({-7, "a"}) == {"a", -7}
    assert K.slow_sum(Enum.to_list(1..10_000)) == 50_005_000
    many = Map.new(1..100, &{"k#{&1}", &1})
    assert K.double_all(many) == Map.new(1..100, &{"k#{&1}", &1 * 2})
    assert K.double_all(%{}) == %{}
  end

  test "lists of strings, copied or only viewed" do
    lengths = [0, 1, 23, 24, 63, 64, 65, 1000, 100_000]
    texts = for n <- lengths, c <- ["a", "é", "日", "🙂"], do: String.duplicate(c, n)
    assert K.sizes(texts) == Map.new(texts, &{&1, byte_size(&1)})
    assert for(i <- 0..(length(texts) - 1), do: K.word(texts, i)) == texts
    assert K.longest(texts) == String.duplicate("🙂", 100_000)
    assert K.longest([]) == ""
    assert K.longest(["", ""]) == ""

    # More than any buffer starts with, and parts of other binaries.
    many = for i <- 1..5_000, do: binary_part("item #{i}", 2, 4)
    assert K.word(many, 4_999) == List.last(many)
    assert map_size(K.sizes(many)) == length(Enum.uniq(many))
    assert %{tags: ^texts} = K.birthday(%{name: "Ana", age: 1, tags: texts, at: nil})
  end

  test "each string of a list has to be valid by itself" do
    <<first::binary-size(1), rest::binary>> = "é"

    for call <- [&K.sizes/1, &K.longest/1],
        {list, part} <- [
          {[first, rest], "[0]"},
          {["ok", "x" <> first, rest <> "x"], "[1]"},
          {["ok", first], "[1]"},
          {["ok", String.duplicate("a", 100) <> <<255>>], "[1]"},
          {["ok", :no], "[1]"},
          {["ok", <<1::3>>], "[1]"}
        ] do
      message = Exception.message(assert_raise(Bloodier.ArgumentError, fn -> call.(list) end))
      assert message =~ part
      assert message =~ "a UTF-8 string"
    end

    assert_raise Bloodier.ArgumentError, ~r/a proper list/, fn -> K.longest(["a" | "b"]) end
    assert_raise Bloodier.TrapError, fn -> K.word(["a"], 1) end
  end

  test "structs, nested values and options" do
    assert %Point{x: 2.0, y: 2.0} == K.shift(%Point{x: 1.0, y: 2.0}, nil)
    assert %Point{x: 5.0} = K.shift(%{x: 1.0, y: 2.0}, 4.0)

    user = %{name: "Ana", age: 41, tags: ["a", "b"], at: %{x: 1.0, y: 2.0}}
    assert %{name: "Ana", age: 42, tags: ["a", "b"], at: %Point{x: 1.0}} = K.birthday(user)
    assert %{at: nil} = K.birthday(%{user | at: nil})
  end

  test "enums" do
    assert K.shapes() == [:dot, {:circle, 1.5}, {:rect, %{w: 2, h: 3}}]
    assert Enum.map(K.shapes(), &K.area/1) == [0.0, 2.25, 6.0]
  end

  test "failures are tagged tuples, unit is :ok" do
    assert K.mean([1.0, 3.0]) == {:ok, 2.0}
    assert K.mean([]) == {:error, :empty}
    assert K.mean([1.0, 1.0, 1.0, 1.0]) == {:error, {:too_many, 4}}
    assert K.nothing() == :ok
  end

  test "a wrong argument says which part is wrong, what fits and what came" do
    for {call, parts} <- [
          {fn -> K.add(1, "2") end,
           ["Kitchen.add/2: argument 2 (b)", "from -9223372036854775808", ~S(got: "2")]},
          {fn -> K.mean([1.0, :a]) end, ["argument 1 (xs)", "at: xs[1]", "a float", "got: :a"]},
          {fn -> K.mean([1.0, 2]) end, ["at: xs[1]", "the integer 2. Write 2.0"]},
          {fn -> K.mean([1.0 | 2.0]) end, ["a proper list"]},
          {fn -> K.greet(<<255>>) end, ["(name)", "not valid UTF-8"]},
          {fn -> K.area({:circle, 1.0, 2.0}) end,
           ["(s)", "one of :dot, {:circle, float}, {:rect, %{w: integer, h: integer}}"]},
          {fn -> K.area({:circle, "x"}) end, ["at: s{1}", "a float"]},
          {fn -> K.area({:rect, %{w: 1, h: nil}}) end, ["at: s{1}.h", "got: nil"]},
          {fn -> K.double_all(%{"a" => -1}) end, [~S(at: m["a"]), "from 0 to 4294967295"]},
          {fn -> K.double_all(%{a: 1}) end, ["at: m key", "a UTF-8 string", "got: :a"]},
          {fn -> K.swap({1, "a", 2}) end, ["a tuple {integer, string}"]},
          {fn -> K.birthday(%{name: "Ana", age: 256, tags: [], at: nil}) end,
           ["at: u.age", "from 0 to 255", "got: 256"]},
          {fn -> K.birthday(%{name: "Ana", age: 1, tags: ["a", :b], at: nil}) end,
           ["at: u.tags[1]"]},
          {fn -> K.birthday(%{name: "Ana", age: 1, tags: [], at: %{x: 1.0}}) end,
           ["at: u.at", "no :y key"]},
          {fn -> K.birthday(%{"name" => "Ana"}) end, ["no :name key", "Use atom keys"]},
          {fn -> K.reverse([1, 2]) end, ["Blood bytes are Elixir binaries"]},
          {fn -> K.invert(:x) end, ["(data)", "a binary"]}
        ] do
      message = Exception.message(assert_raise(Bloodier.ArgumentError, call))
      for part <- parts, do: assert(message =~ part)
    end

    assert %{function: :add, arity: 2, index: 2, value: nil} =
             assert_raise(Bloodier.ArgumentError, fn -> K.add(1, nil) end)

    # The failure leaves nothing behind for the next call.
    assert K.add(1, 2) == 3
  end

  test "every value the decoders refuse is explained, and no value they take is" do
    samples = [
      0,
      -1,
      255,
      256,
      1.5,
      nil,
      true,
      :dot,
      "a",
      <<255>>,
      <<1::3>>,
      [],
      [1],
      [1.0],
      ["a"],
      [1 | 2],
      {},
      {1, "a"},
      {:circle, 1.0},
      {:rect, %{w: 1, h: 2}},
      %{},
      %{"a" => 1},
      %{x: 1.0, y: 2.0}
    ]

    for %{name: name, params: [%{type: type}]} <- K.__bloodier__().functions,
        name != "spin",
        v <- samples do
      refused? =
        try do
          apply(K, String.to_atom(name), [v])
          false
        rescue
          Bloodier.ArgumentError -> true
          _ in [Bloodier.TrapError, ArithmeticError] -> false
        end

      assert {name, v, refused?} == {name, v, Bloodier.Explain.mismatch(type, v) != nil}
    end
  end

  test "`mut` parameters come back edited, and the original stays as it was" do
    bin = :crypto.strong_rand_bytes(100_000)
    copy = :binary.copy(bin)
    assert K.invert(K.invert(bin)) == bin
    assert K.invert(<<0, 255>>) == <<255, 0>>
    assert bin == copy
    assert K.invert("") == ""
    small = "ab"
    refute K.invert(small) == small
    assert small == "ab"

    assert K.doubled([1.0, 2.5]) == [2.0, 5.0]
    assert K.doubled([]) == []
    assert_raise ArithmeticError, fn -> K.doubled([1.7e308]) end

    assert K.set("abc", 1) == {:ok, <<"a", 0, "c">>}
    assert K.set("", 1) == {:error, :empty}
    assert %{reason: :bounds_check} = assert_raise(Bloodier.TrapError, fn -> K.set("abc", 3) end)

    assert %{spec: "invert(binary()) :: binary()"} =
             Enum.find(K.__bloodier__().functions, &(&1.name == "invert"))
  end

  test "lists of strings, short and long, few and many" do
    for parts <- [
          ["a"],
          ["a", "", "é"],
          Enum.map(1..5000, &"w#{&1}"),
          List.duplicate("", 50),
          List.duplicate(String.duplicate("x", 300), 20),
          [String.duplicate("y", 400) | List.duplicate("z", 40)]
        ] do
      assert K.split(Enum.join(parts, ",")) == parts
      assert K.sizes(parts) == Map.new(parts, &{&1, byte_size(&1)})
    end

    # 23 and 64 are where strings leave Blood's inline form and the stack buffer.
    for n <- [22, 23, 24, 63, 64, 65, 1000] do
      s = String.duplicate("q", n)
      assert K.sizes([s]) == %{s => n}
      assert_raise Bloodier.ArgumentError, fn -> K.sizes([s <> <<255>>]) end
    end

    bin = :crypto.strong_rand_bytes(3000)
    for n <- [1, 64, 65, 500], do: assert(IO.iodata_to_binary(K.chunks(bin, n)) == bin)
  end

  test "traps raise with the line in the .ex file, and the VM goes on" do
    line = line_of("pub fn at(")
    error = assert_raise Bloodier.TrapError, fn -> K.at([1], 9) end
    assert %{reason: :bounds_check} = error
    message = Exception.message(error)
    assert message =~ "Kitchen.at/2 trapped: bounds_check, index 9 out of bounds for len 1"
    assert message =~ "at: test/support/kitchen.ex:#{line} (in at)"
    assert message =~ "fix: check the index first"
    refute message =~ "native"
    assert K.at([1], 0) == 1

    assert %{reason: :integer_overflow} =
             assert_raise(Bloodier.TrapError, fn -> K.add(9_223_372_036_854_775_807, 1) end)
  end

  test "NaN and infinity raise ArithmeticError" do
    assert_raise ArithmeticError, fn -> K.divide(0.0, 0.0) end
    assert K.divide(1.0, 2.0) == 0.5
  end

  test "a step budget stops a runaway call" do
    assert is_integer(K.spin(10))

    assert %{reason: :step_budget_exceeded} =
             assert_raise(Bloodier.TrapError, fn -> K.spin(1_000_000_000_000) end)
  end

  test "lists of numbers check every element" do
    assert K.slow_sum([]) == 0
    assert K.numbers([1, 65_535], [-128, 127]) == {[1, 65_535], [-128, 127]}
    assert_raise Bloodier.ArgumentError, fn -> K.numbers([65_536], []) end
    assert_raise Bloodier.ArgumentError, fn -> K.numbers([1], [0, -129]) end
    assert_raise Bloodier.ArgumentError, fn -> K.slow_sum([1, 2 | 3]) end
    assert_raise Bloodier.ArgumentError, fn -> K.slow_sum(Enum.to_list(1..500) ++ [:x]) end
    assert_raise Bloodier.ArgumentError, fn -> K.slow_sum(%{}) end
    # 64 is where the buffer first grows.
    for n <- [63, 64, 65, 128, 129], do: assert(K.slow_sum(List.duplicate(1, n)) == n)
  end

  test "nested lists of numbers and a list of floats that is not finite" do
    assert K.rows([[1.0, 2.0], [], [3.0]]) == [3.0, 0.0, 3.0]
    assert_raise ArithmeticError, fn -> K.ratios([1.0], 0.0) end
    assert K.ratios([1.0], 2.0) == [0.5]
  end

  test "binaries are read in place, whatever their size or origin" do
    big = :crypto.strong_rand_bytes(100_000)
    assert K.reverse(K.reverse(big)) == big

    assert K.reverse(binary_part(big, 7, 9)) ==
             big
             |> binary_part(7, 9)
             |> :binary.bin_to_list()
             |> Enum.reverse()
             |> :binary.list_to_bin()

    assert_raise Bloodier.ArgumentError, fn -> K.reverse(<<1::3>>) end
    assert K.greet(String.duplicate("é", 1000)) == "hello, " <> String.duplicate("é", 1000)
  end

  test "typed results still report traps and non-finite floats" do
    assert_raise Bloodier.TrapError, fn -> K.slow_sum([9_223_372_036_854_775_807, 1]) end
    assert_raise ArithmeticError, fn -> K.divide(1.0, 0.0) end
    assert K.divide(1.0, 1.0) == 1.0
    assert_raise Bloodier.ArgumentError, fn -> K.negate(:maybe) end
  end

  test "failed calls do not leak their buffers" do
    list = Enum.to_list(1..50_000) ++ [9_223_372_036_854_775_807]

    fail = fn n ->
      for _ <- 1..n, do: assert_raise(Bloodier.TrapError, fn -> K.trap_after(list) end)
    end

    texts = List.duplicate(String.duplicate("a", 1000), 500)

    fail_texts = fn n ->
      for _ <- 1..n,
          do: assert_raise(Bloodier.ArgumentError, fn -> K.longest(texts ++ [<<255>>]) end)
    end

    fail.(50)
    fail_texts.(50)
    before = :erlang.memory(:system)
    fail.(400)
    fail_texts.(400)
    # 400 leaked buffers would be 200 MB. Other tests run at the same time and use some too.
    assert :erlang.memory(:system) - before < 100_000_000
  end

  test "many processes can call, fail and trap at once" do
    1..400
    |> Task.async_stream(fn i ->
      assert K.add(i, 1) == i + 1
      assert_raise Bloodier.TrapError, fn -> K.at([], i) end
      assert_raise Bloodier.ArgumentError, fn -> K.add(i, nil) end
      assert K.mean([i * 1.0]) == {:ok, i * 1.0}
    end)
    |> Enum.each(&assert {:ok, _} = &1)
  end

  test "allowed services work and pick a dirty scheduler" do
    assert {:ok, text} = Bloodier.Files.read("mix.exs")
    assert text == File.read!("mix.exs")
    assert {:error, {:io_error, %{path: "nope"}}} = Bloodier.Files.read("nope")
    assert [%{name: "read", schedule: :dirty_io}] = Bloodier.Files.__bloodier__().functions
  end

  test "docs and specs come from Blood" do
    assert %{doc: "Adds two numbers.", spec: "add(integer(), integer()) :: integer()"} =
             Enum.find(K.__bloodier__().functions, &(&1.name == "add"))
  end

  defp line_of(text) do
    "test/support/kitchen.ex"
    |> File.read!()
    |> String.split("\n")
    |> Enum.find_index(&(&1 =~ text))
    |> Kernel.+(1)
  end
end
