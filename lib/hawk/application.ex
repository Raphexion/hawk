defmodule Hawk.Application do
  @moduledoc false

  # Hawk runs no processes of its own. It starts so that tracing is on before the
  # host application serves anything.
  use Application

  @impl true
  def start(_type, _args) do
    :ok = Hawk.OpenTelemetry.setup()
    Supervisor.start_link([], strategy: :one_for_one, name: Hawk.Supervisor)
  end
end
