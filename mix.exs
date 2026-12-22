defmodule ReqVerbose.MixProject do
  use Mix.Project

  @version "0.1.0-rc.0"
  @source_url "https://github.com/go9/req_verbose"

  def project do
    [
      app: :req_verbose,
      version: @version,
      elixir: "~> 1.18",
      deps: deps(),
      description: "Req plugin that logs the HTTP exchange, like curl -v.",
      package: [licenses: ["Apache-2.0"], links: %{"GitHub" => @source_url}],
      docs: [
        main: "ReqVerbose",
        extras: ["CHANGELOG.md"],
        source_url: @source_url,
        source_ref: "v#{@version}"
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:req, "~> 0.8.0-rc.0"},
      {:plug, "~> 1.16", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.38", only: :dev, runtime: false}
    ]
  end
end
