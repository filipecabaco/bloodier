defmodule Bloodier.ExplainTest do
  use ExUnit.Case, async: true

  alias Bloodier.Explain

  @u8 {:int, "u8"}
  @point {:struct, "Point", [{"x", :f64}, {"name", {:option, :str}}]}
  @shape {:enum, "Shape",
          [{"Dot", :unit}, {"Line", {:tuple, [@u8, :str]}}, {"At", {:struct, [{"p", @point}]}}]}

  test "an error about a module that is gone still says what came" do
    e = %Bloodier.ArgumentError{module: No.Such, function: :f, arity: 1, index: 1, value: :x}
    assert Exception.message(e) == "No.Such.f/1: argument 1 has the wrong type, got: :x"
  end

  test "every type is described in Elixir's words" do
    for {type, text} <- [
          {{:int, "i8"}, "an integer from -128 to 127 (i8)"},
          {{:int, "u64"}, "an integer from 0 to 18446744073709551615 (u64)"},
          {:f32, "a float (f32)"},
          {{:vec, @u8}, "a binary"},
          {{:slice, :bool}, "a list, each element true or false"},
          {{:option, :str}, "nil, or a UTF-8 string"},
          {{:tuple, [:bool, :f64, {:vec, @u8}, {:tuple, [@u8]}]},
           "a tuple {boolean, float, binary, {integer}}"},
          {{:map, :str, {:map, @u8, {:vec, :str}}},
           "a map from string to %{integer => [string]}"},
          {@point, "a map with x: float, name: string | nil"},
          {@shape,
           "one of :dot, {:line, integer, string}, {:at, %{p: %{x: float, name: string | nil}}}"},
          {{:tuple, [@shape, {:ref, "native.T"}]},
           "a tuple {:dot | {:line, integer, string} | {:at, %{p: %{x: float, name: string | nil}}}, T reference}"},
          {{:handle, "Ref", {:ref, "native.T"}},
           "a T reference, made by this module since it was last compiled"},
          {{:tuple, [{:handle, "Ref", {:ref, "a.T"}}, :unknown]}, "a tuple {T reference, term}"},
          {{:fn, [{:view, @u8}], :bool}, "a function of 1 argument, which returns true or false"},
          {{:fn, [], :unit}, "a function of 0 arguments"},
          {:unknown, "another type"}
        ],
        do: assert(Explain.expected(type) == text)
  end

  test "values that fit have no mismatch" do
    for {type, value} <- [
          {{:option, :bool}, nil},
          {{:option, :bool}, true},
          {@shape, :dot},
          {@shape, {:line, 1, "a"}},
          {@shape, {:at, %{p: %{x: 1.0, name: nil}}}},
          {{:map, :str, {:vec, @u8}}, %{"a" => <<255>>}},
          {{:handle, "Ref", {:ref, "a.T"}}, make_ref()},
          {{:fn, [{:view, @u8}], :unit}, &is_atom/1},
          {:unknown, :anything}
        ],
        do: assert(Explain.mismatch(type, value) == nil)
  end

  test "the path leads to the part that is wrong" do
    for {type, value, path, got} <- [
          {{:vec, @point}, [%{x: 1.0, name: nil}, %{x: 1.0, name: 3}], "[1].name", "3"},
          {{:map, :str, @u8}, %{"a" => 256}, "[\"a\"]", "256"},
          {{:map, :str, @u8}, %{a: 1}, " key", ":a"},
          {{:map, :str, @u8}, [], "", "[]"},
          {@shape, {:line, 1, :a}, "{2}", ":a"},
          {@shape, {:line, 1}, "", "{:line, 1}"},
          {@shape, {:at, %{p: %{x: "1", name: nil}}}, "{1}.p.x", "\"1\""},
          {{:tuple, [@u8, :bool]}, {1, 0}, "{1}", "0"},
          {{:tuple, [@u8]}, {1, 0}, "", "{1, 0}"},
          {{:vec, :bool}, [true | false], "", "[true | false], whose tail is not a list"},
          {{:vec, @u8}, [1], "", "[1]"},
          {{:vec, :bool}, %{}, "", "%{}"},
          {@point, %{"x" => 1.0}, "",
           ~s|%{"x" => 1.0}, which has no :x key, only the string "x". Use atom keys|},
          {@point, 1, "", "1"},
          {{:ref, "a.T"}, 1, "", "1"},
          {{:fn, [], :unit}, &is_atom/1, "", "&:erlang.is_atom/1"}
        ] do
      assert {^path, _, ^got} = Explain.mismatch(type, value)
    end
  end
end
