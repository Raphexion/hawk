import Config

config :hawk, ecto_repos: [Videdal.Repo]
config :hawk, :cursor_secret, String.duplicate("hawk-test-secret-", 4)

# What read(:all) means for the Videdal example app's policies.
config :hawk, :roles, all: [:system, :public, :school_admin, :principal, :teacher, :student, :parent, :agent]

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
