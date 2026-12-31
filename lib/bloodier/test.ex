defmodule Bloodier.Test do
  @moduledoc """
  Runs the `test` blocks of a module's Blood code as ExUnit tests.

      defmodule MyApp.NativeTest do
        use ExUnit.Case, async: true
        use Bloodier.Test, module: MyApp.Native
      end

  Blood shrinks failing property tests, so the output shows the smallest input
  that fails. Needs the Blood compiler.
  """
  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      module = Keyword.fetch!(opts, :module)

      # One start of Blood runs them all.
      setup_all do
        %{unquote(module) => Bloodier.Test.run(unquote(module))}
      end

      for name <- Bloodier.Test.names(module) do
        @tag :blood
        test "blood: #{name}", %{unquote(module) => results} do
          with {:error, output} <- Bloodier.Test.result(results, unquote(name)),
               do: flunk(output)
        end
      end
    end
  end

  @doc false
  def names(module) do
    names =
      for text <- sources(module.__bloodier__().config.source),
          [_, name] <- Regex.scan(~r/^\s*test\s+"((?:[^"\\]|\\.)*)"/m, text),
          do: Regex.replace(~r/\\(["\\])/, name, "\\1")

    # Two namespaces of a crate can use one name, and ExUnit wants each once.
    Enum.uniq(names)
  end

  defp sources({:inline, chunks}), do: Enum.map(chunks, &elem(&1, 1))

  defp sources({:crate, path}),
    do:
      path
      |> Bloodier.Stage.crate_files()
      |> Enum.filter(&String.ends_with?(&1, ".blood"))
      |> Enum.map(&File.read!/1)

  @doc false
  def run(module) do
    config = module.__bloodier__().config

    # The folder can hold a later edit that did not compile, and has been undone since.
    Bloodier.Stage.write(config)
    Bloodier.Compiler.run_tests(config)
  end

  # Blood puts the namespace in front of the name.
  @doc false
  def result({:error, _} = refused, _), do: refused

  def result({:ok, results}, name) do
    case for {full, result} <- results, String.ends_with?(full, "." <> name), do: result do
      [] -> {:error, "Blood did not run a test with this name"}
      found -> Enum.find(found, :ok, &(&1 != :ok))
    end
  end
end
