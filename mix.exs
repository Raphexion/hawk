defmodule Hawk.MixProject do
  use Mix.Project

  @version "0.14.1"
  @source_url "https://github.com/Raphexion/hawk"
  @description "Opinionated Phoenix foundation for policy-safe resources across LiveView and JSON:API"

  def project do
    [
      app: :hawk,
      version: @version,
      description: @description,
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: dialyzer(),
      aliases: aliases(),
      test_coverage: test_coverage(),
      docs: docs(),
      package: package()
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: [
        "lib",
        "mix.exs",
        "README.md",
        "guides",
        "LICENSE",
        "CHANGELOG.md",
        ".formatter.exs"
      ]
    ]
  end

  defp docs do
    [
      main: "Hawk",
      source_url: @source_url,
      # Release history intentionally references removed APIs.
      skip_undefined_reference_warnings_on: ["CHANGELOG.md"],
      extras: [
        "README.md",
        "CHANGELOG.md",
        "guides/resources.md",
        "guides/json-api.md",
        "guides/live-view.md",
        "guides/authentication.md",
        "guides/real-time.md",
        "guides/openapi.md",
        "guides/queries-and-actions.md",
        "guides/development.md",
        "guides/contributing.md",
        "guides/preserves-roots.md",
        "guides/access-token-authentication.md"
      ],
      groups_for_modules: [
        "Resource facade": [Hawk.Resource],
        "DSL modules": [
          Hawk.Model,
          Hawk.Reader.Resource,
          Hawk.Reader.FilterSet,
          Hawk.Writer.Resource,
          Hawk.Policy,
          Hawk.Actions,
          Hawk.Query,
          Hawk.JsonApi.Resource,
          Hawk.LiveView.Resource
        ],
        "Adapters & rendering": [
          Hawk.JsonApi.Controller,
          Hawk.JsonApi.Router,
          Hawk.JsonApi.Routes,
          Hawk.JsonApi.Document,
          Hawk.JsonApi.Request,
          Hawk.JsonApi.Schema,
          Hawk.LiveView,
          Hawk.LiveView.Page,
          Hawk.LiveView.Composed,
          Hawk.LiveView.AuthorityHook,
          Hawk.OpenApi,
          Hawk.OpenApi.Controller
        ],
        "Runtime values": [
          Hawk.Authority,
          Hawk.Authority.Plug,
          Hawk.Authority.Session,
          Hawk.PhoenixAuth,
          Hawk.Token.Verifier,
          Hawk.Token.JWT,
          Hawk.Token.BearerPlug,
          Hawk.MutationContext,
          Hawk.RepositoryBoundary,
          Hawk.Result,
          Hawk.Error,
          Hawk.InputError,
          Hawk.Errors,
          Hawk.Filter,
          Hawk.Reader.Coordinates
        ],
        "Real-time": [
          Hawk.PubSub,
          Hawk.PubSub.Event,
          Hawk.PubSub.TopicStrategy,
          Hawk.PubSub.DefaultTopics
        ],
        Plans: [Hawk.Plan, Hawk.Plans, Hawk.Plans.Registry, Hawk.Plans.Spec, Hawk.Multi],
        "Validation & contracts": [
          Hawk.Resource.Validation,
          Hawk.Resource.Convention,
          Hawk.Query.Validation,
          Hawk.ResourceContract
        ],
        Observability: [Hawk.Telemetry, Hawk.OpenTelemetry],
        "Test helpers": [
          Hawk.ResourceContractCase,
          Hawk.JsonApiControllerCase,
          Hawk.Policy.Assertions
        ],
        "Mix tasks": [
          Mix.Tasks.Hawk.Gen.Resource,
          Mix.Tasks.Hawk.Validate,
          Mix.Tasks.Hawk.Openapi,
          Mix.Tasks.Hawk.Plans.Spec
        ]
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [
        "ecto.create": :test,
        "ecto.drop": :test,
        "ecto.migrate": :test,
        "ecto.rollback": :test,
        "ecto.setup": :test,
        "ecto.reset": :test
      ]
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      mod: {Hawk.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      # Hawk provides reusable Ecto/PostgreSQL infrastructure, but host
      # applications own their concrete Repo modules and database config.
      # 3.11 adds values/2, which scoped write policies use.
      {:ecto, ">= 3.11.0 and < 4.0.0"},
      {:ecto_sql, ">= 3.11.0 and < 4.0.0"},
      {:postgrex, ">= 0.15.0 and < 1.0.0"},
      # Optional: coordinate filters target PostGIS geography(Point, 4326)
      # columns. Host applications opt in by depending on geo_postgis too.
      {:geo_postgis, "~> 3.7", optional: true},
      {:telemetry, "~> 1.0"},
      # Hawk creates spans through the API. It does nothing until the host
      # application installs an SDK, which also decides export and sampling.
      {:opentelemetry_api, "~> 1.4"},
      {:opentelemetry, "~> 1.5", only: :test},
      # Phoenix is a required dependency: Hawk generates JSON:API controllers and
      # LiveView helpers that call Phoenix/Plug directly. Host applications still
      # own their Repo, authentication, and supervision tree.
      {:phoenix, "~> 1.7"},
      {:phoenix_live_view, "~> 1.0"},
      {:phoenix_ecto, "~> 4.0"},
      {:phoenix_pubsub, "~> 2.1"},
      {:jason, "~> 1.4"},
      {:jose, "~> 1.11"},
      # Test factories and response schema validation
      {:ex_machina, "~> 2.8", only: :test},
      {:jsv, "~> 0.27.0", only: :test},
      # Code quality
      {:dialyxir, "~> 1.3", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      # Documentation
      {:ex_doc, "~> 0.40", only: :docs, runtime: false}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/videdal", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp aliases do
    [
      "ecto.setup": ["ecto.create --quiet", "ecto.migrate --quiet"],
      "ecto.reset": ["ecto.drop --quiet", "ecto.setup"],
      # `mix test` is the complete local gate: validate every Hawk resource's
      # contract, then run the full suite.
      test: ["hawk.validate", "test"]
    ]
  end

  defp test_coverage do
    [
      summary: [threshold: 85],
      # Cover only the Hawk library itself. The Videdal example app and the
      # Hawk.Test* helpers are compiled under `elixirc_paths(:test)` to
      # exercise Hawk, but they are test fixtures, not shipped code.
      ignore_modules: [~r/^Videdal\b/, ~r/^Hawk\.Test\./, Hawk.TestConn, Hawk.TestSocket]
    ]
  end

  defp dialyzer do
    [
      plt_add_apps: [:ex_unit, :mix],
      ignore_warnings: dialyzer_ignore_warnings(),
      list_unused_filters: true,
      plt_local_path: "priv/plts/project.plt",
      plt_core_path: "priv/plts/core.plt"
    ]
  end

  # OTP 28's MapSet types produce compatibility-only opaque warnings for code
  # that passes MapSets between generated readers and Hawk's public APIs.
  defp dialyzer_ignore_warnings do
    if :erlang.system_info(:otp_release) |> List.to_integer() == 28 do
      "dialyzer_ignore.exs"
    end
  end
end
