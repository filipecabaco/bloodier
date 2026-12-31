defmodule App.MixProject do
  use Mix.Project

  def project, do: [app: :app, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  def application, do: [mod: {App, []}, extra_applications: [:logger]]

  # Plain Elixir: nothing here comes from Bloodier.
  defp deps, do: [{:libcluster, "~> 3.6"}]
end
