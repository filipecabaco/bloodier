defmodule Bloodier.Sample do
  @moduledoc false
  # Compiles a module with Blood code in the middle of a test.

  import ExUnit.Assertions

  defmodule Odd do
    @moduledoc false
    defstruct x: 1, range: 1..2
  end

  defmodule Pin do
    @moduledoc false
    defstruct [:x, :y, :label, tags: [], seen: false, count: 3, note: "né", size: 1.5, extra: %{}]
  end

  @doc """
  Compiles a module that starts with `use` and `head`, written as source, and returns it
  with its code. The Blood code starts on line 5 of `lib/sample.ex`, two columns in.
  Without any, the module has no `~B`.
  """
  def define(name, head, blood \\ nil) do
    blood = if blood, do: ["~B'''\n", String.replace(blood, ~r/^/m, "  "), "\n  '''"], else: ""

    [compiled] =
      Code.compile_string(
        "defmodule #{name} do\n  use #{head}\n\n  #{blood}\nend\n",
        "lib/sample.ex"
      )

    compiled
  end

  @doc "Compiles a module of this application with these options, and returns it."
  def compile(name, opts \\ "", blood) do
    {module, _} =
      define(name, "Bloodier, otp_app: :bloodier#{if opts != "", do: ", "}#{opts}", blood)

    module
  end

  @doc "The error for a module that must not compile."
  def refused(name, opts \\ "", blood),
    do: assert_raise(Bloodier.CompileError, fn -> compile(name, opts, blood) end)

  @doc """
  Checks modules that must not compile, all at once. Each is `{name, opts, blood, problem}`,
  and `problem` has the `code:` and parts of the `message:` and `fix:` of the only problem
  found, or of the first one with `first: true`.
  """
  def assert_refused(test, samples) do
    samples
    |> Task.async_stream(
      fn {name, opts, blood, _} -> refused("#{inspect(test)}.#{name}", opts, blood) end,
      timeout: :infinity
    )
    |> Enum.zip_with(samples, fn {:ok, error}, {name, _, _, problem} ->
      {first?, problem} = Keyword.pop(problem, :first, false)
      assert [found | more] = error.diagnostics
      assert first? or more == [], "#{name} has more problems: #{inspect(more)}"

      for {key, expected} <- problem do
        given = Map.fetch!(found, key)
        same? = if is_atom(expected), do: given == expected, else: given =~ expected
        assert same?, "#{name} has another #{key}: #{inspect(given)}"
      end
    end)
  end

  @doc "Waits until `fun` gives something other than `nil` or `false`, for two seconds at most."
  def eventually(fun, tries \\ 200) do
    cond do
      result = fun.() -> result
      tries == 0 -> nil
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  @doc "Where the program behind a module with `port:` is."
  def program(module),
    do: Path.join([:code.priv_dir(:bloodier), "native", module.__bloodier__().library <> ".port"])
end
