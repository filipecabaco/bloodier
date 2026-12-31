defmodule Bloodier.RoundTripTest do
  use ExUnit.Case, async: true

  alias Bloodier.Sample

  # Built anew on every run, so that this also checks the code generator and not a cached file.
  setup_all do
    blood = """
    // #{System.os_time()}
    pub struct P { x: f32, on: bool, m: Map<str, i64> }
    pub enum E { Dot, Pair(bool, f32), At { p: P } }
    pub struct Empty { }
    pub struct Box { n: i64 }
    pub struct Shelf { first: Box, named: Map<str, Box> }
    pub fn flags(xs: Vec<bool>) -> Vec<bool> { xs.clone() }
    pub fn halves(xs: Vec<f32>) -> Vec<f32> { xs.clone() }
    pub fn point(p: P) -> P { p.clone() }
    pub fn shapes(es: [E]) -> Vec<E> { es.to_vec() }
    pub fn maps(m: Map<i64, Vec<str>>) -> Map<i64, Vec<str>> { m.clone() }
    pub fn pair(t: (bool, Option<str>, Vec<u8>)) -> (bool, Option<str>, Vec<u8>) { (t.0, t.1.clone(), t.2.clone()) }
    pub fn nested(n: i64) -> Vec<Result<i64, str>> { [half(i) for i in 0..n] }
    fn half(i: i64) -> Result<i64, str> { if i % 2 == 0 { .Ok(i / 2) } else { .Err("${i} is odd") } }
    pub fn nothing(n: i64) -> i64 fails { Empty } { if n == 0 { fail Empty { } }; n }
    pub fn small(m: Map<i16, f32>) -> Map<i16, f32> { m.clone() }
    pub fn maybe(x: Option<u16>) -> Option<u16> { x }
    pub fn new(n: i64) -> Box { Box { n } }
    pub fn shelf(n: i64) -> Shelf {
        let named: Map<str, Box> = Map.new()
        for i in 0..n { named.insert("b${i}", Box { n: i }) }
        Shelf { first: Box { n: n }, named: move named }
    }
    pub fn read(b: Box) -> i64 { b.n }
    pub fn pick(all: [bloodier.Ref<Box>], i: u64) -> bloodier.Ref<Box> { all[i] }
    """

    opts = "refs: [:Box], structs: [P: Bloodier.RoundTripTest.P]"
    %{m: Sample.compile("Bloodier.RoundTripTest.All", opts, blood)}
  end

  defmodule P do
    defstruct [:x, :on, m: %{}]
  end

  test "values come back as they went", %{m: m} do
    p = %P{x: 0.5, on: true, m: %{"a" => -1, "é" => 2}}

    for {f, value} <- [
          flags: [true, false, true],
          flags: [],
          halves: [0.5, -2.0],
          point: p,
          shapes: [:dot, {:pair, false, 1.5}, {:at, %{p: p}}],
          maps: %{1 => ["a", ""], -5 => []},
          maps: %{},
          small: %{-300 => 0.5, 7 => -1.5},
          maybe: 65_535,
          maybe: nil,
          pair: {true, nil, <<0, 255>>},
          pair: {false, "x", ""}
        ],
        do: assert(apply(m, f, [value]) == value)
  end

  test "results inside values, and a failure without fields", %{m: m} do
    assert m.nested(4) == [ok: 0, error: "1 is odd", ok: 1, error: "3 is odd"]
    assert m.nothing(1) == {:ok, 1}
    assert m.nothing(0) == {:error, :empty}
  end

  test "a borrowed reference can be returned", %{m: m} do
    boxes = Enum.map(1..3, &m.new/1)
    assert boxes |> m.pick(1) |> m.read() == 2
  end

  test "references in a struct and in a map are kept", %{m: m} do
    assert %{first: first, named: named} = m.shelf(3)
    assert m.read(first) == 3

    assert Map.new(named, fn {name, box} -> {name, m.read(box)} end) == %{
             "b0" => 0,
             "b1" => 1,
             "b2" => 2
           }
  end
end
