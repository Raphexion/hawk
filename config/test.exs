import Config

config :hawk, ecto_repos: [Videdal.Repo]
config :hawk, :cursor_secret, String.duplicate("hawk-test-secret-", 4)

# What read(:all) means for the Videdal example app: every signed-in role, and
# not visitors (:public). See the "Access strategy" section of the Videdal moduledoc.
config :hawk, :read_all, [:system, :school_admin, :principal, :teacher, :student, :parent]

# Every app decides: true, false, or `hide: [...]` for ids that must stay out.
config :hawk, :tracing, true

# Tests receive finished spans themselves; nothing is exported.
config :opentelemetry, span_processor: :simple, traces_exporter: :none

repo_config =
  case System.get_env("HAWK_DATABASE_URL") do
    nil ->
      [
        database: "hawk_test",
        hostname: "localhost",
        pool: Ecto.Adapters.SQL.Sandbox,
        types: Videdal.PostgresTypes,
        telemetry_prefix: [:videdal, :repo],
        log: false
      ]

    database_url ->
      [
        url: database_url,
        pool: Ecto.Adapters.SQL.Sandbox,
        types: Videdal.PostgresTypes,
        telemetry_prefix: [:videdal, :repo],
        log: false
      ]
  end

config :hawk, Videdal.Repo, repo_config
