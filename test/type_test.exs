defmodule Bloodier.TypeTest do
  use ExUnit.Case, async: true

  alias Bloodier.Type

  test "signatures are read and written back" do
    for sig <- [
          "a: i64, b: f32",
          "xs: [u8], ys: [view str]",
          "m: Map<str, Vec<(bool, Option<f64>)>>",
          "r: Result<(), n.Bad>",
          "h: Vec<bloodier.RefMut<n.T>>",
          "f: |i64, move str| -> ()",
          "f: || -> Vec<u8>"
        ] do
      assert {:ok, f} = Type.parse_fn("pub fn n.f(#{sig}) -> bool")
      assert Enum.map_join(f.params, ", ", &"#{&1.name}: #{Type.param(&1.type)}") == sig
    end
  end

  test "each way to write a function type means the same" do
    fun = fn sig ->
      {:ok, %{params: [%{type: type}]}} = Type.parse_fn("pub fn f(g: #{sig}) -> bool")
      Type.render(type)
    end

    assert fun.("str -> u8") == "|str| -> u8"
    assert fun.("(str, bool) -> u8") == "|str, bool| -> u8"
    assert fun.("() -> u8") == "|| -> u8"
    assert fun.("|str, bool| -> u8") == "|str, bool| -> u8"
  end

  test "modes, services and failures" do
    sig = "pub fn n.f(mut a: [u8], move b: str) needs { std.sys.Fs, std.sys.Env } fails { n.E }"

    assert {:ok, %{ret: :unit, needs: ["std.sys.Fs", "std.sys.Env"], fails: ["n.E"], params: ps}} =
             Type.parse_fn(sig)

    assert [%{mode: :mut}, %{mode: :move}] = ps
    assert Enum.map(ps, &Type.mode(&1.mode)) == ["mut ", "move "]
  end

  test "what has no term is refused, with the part it was found in" do
    for {sig, near} <- [
          {"f(x: Box<u8>)", "Box<..>"},
          {"f(x: view T)", "view"},
          {"f(x: [u8; 4])", "[..]"},
          {"f(g: |mut T| -> ())", "|mut ..|"},
          {"f(g: |u8|)", "|..|"},
          {"f(x)", "x"},
          {"f(x: )", ")"},
          {"f(x:", "end of signature"}
        ] do
      assert {:error, message} = Type.parse_fn("pub fn " <> sig)
      assert message =~ near
      assert message =~ "unsupported"
    end

    assert {:error, "unsupported signature" <> _} = Type.parse_fn("struct S")
  end

  test "declarations are read, and others refused" do
    assert Type.parse_decl("@derive(Copy)\npub struct S { pub a: u8, b: Vec<str> }") ==
             {:struct, [{"a", {:int, "u8"}}, {"b", {:vec, :str}}]}

    assert Type.parse_decl("enum E { A, B(u8, str), C { x: f64 } }") ==
             {:enum,
              [
                {"A", :unit},
                {"B", {:tuple, [{:int, "u8"}, :str]}},
                {"C", {:struct, [{"x", :f64}]}}
              ]}

    for text <- ["", "pub fn f() { }", "struct S { 1 }", "enum E { 1 }"],
        do: assert({:unsupported, _} = catch_throw(Type.parse_decl(text)))
  end

  test "typespecs" do
    for {sig, spec} <- [
          {"Result<u8, str>", "{:ok, non_neg_integer()} | {:error, String.t()}"},
          {"Map<str, [u8]>", "%{optional(String.t()) => binary()}"},
          {"(i8, bool)", "{integer(), boolean()}"},
          {"Option<Vec<f32>>", "[float()] | nil"},
          {"bloodier.Ref<n.T>", "reference()"},
          {"n.S", "s()"}
        ] do
      {:ok, f} = Type.parse_fn("pub fn f() -> #{sig}")
      assert Type.spec(f.ret) == spec
    end

    {:ok, %{params: [p]}} = Type.parse_fn("pub fn f(g: |u8, str| -> ()) -> u8")
    assert Type.spec(p.type) == "(non_neg_integer(), String.t() -> any())"
  end
end
