defmodule Bench.MixProject do
  use Mix.Project

  def project do
    [
      app: :bench,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: [{:bloodier, path: ".."}, {:rustler, "~> 0.37"}]
    ]
  end
end
