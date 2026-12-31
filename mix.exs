defmodule Bloodier.MixProject do
  use Mix.Project

  @version "0.0.1"
  @source "https://github.com/filipecabaco/bloodier"
  @site "https://filipecabaco.github.io/bloodier"

  def project do
    [
      app: :bloodier,
      name: "Bloodier",
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      description:
        "Run Blood from Elixir: inline NIFs, isolated ports, whole programs, and Blood nodes in your cluster.",
      source_url: @source,
      homepage_url: @site,
      docs: docs(),
      package: [
        licenses: ["MIT"],
        links: %{
          "GitHub" => @source,
          "Changelog" => "#{@source}/blob/main/CHANGELOG.md",
          "Website" => @site,
          "Blood" => "https://blood-lang.org"
        },
        files:
          ~w(lib native_support blood guides mix.exs README.md CHANGELOG.md LICENSE usage-rules.md .formatter.exs)
      ],
      test_coverage: [
        summary: [threshold: 90],
        # What test/support defines, which is not part of the library.
        ignore_modules: [
          ~r/^Bloodier\.(Calls|Escape|Files|Keeper|Kitchen|Peer|Port\.Calls|Refs|Sample|Shout|Stats)\b/
        ]
      ],
      deps: [
        {:libcluster, "~> 3.6", only: :test},
        {:ex_doc, "~> 0.40", only: :dev, runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :inets, :ssl, :public_key]]

  defp docs do
    guides = ~w(deploying clusters debugging packaging limits)

    [
      main: "readme",
      logo: "docs/logo.svg",
      source_ref: "v#{@version}",
      extras:
        ["README.md"] ++
          Enum.map(guides, &"guides/#{&1}.md") ++ ["usage-rules.md", "CHANGELOG.md", "LICENSE"],
      groups_for_extras: [Guides: ~r"^guides/"],
      groups_for_modules: [Errors: ~r/Error$/]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
