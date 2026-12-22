defmodule Hawk.TestTelemetry do
  @moduledoc """
  Records the Hawk events that the calling process emits.
  """

  def record(fun) do
    id = make_ref()
    :telemetry.attach_many(id, Hawk.Telemetry.events(), &__MODULE__.handle/4, %{pid: self(), id: id})

    try do
      result = fun.()
      {result, flush(id, [])}
    after
      :telemetry.detach(id)
    end
  end

  # The handler is global, but runs in the process that emits the event.
  def handle(event, measurements, metadata, %{pid: pid, id: id}) do
    if self() == pid, do: send(pid, {id, event, measurements, metadata})
  end

  @doc "The recorded events as `{name, phase, metadata}`, for one phase."
  def phase(events, phase) do
    for {[:hawk, name, ^phase], _measurements, metadata} <- events, do: {name, metadata}
  end

  defp flush(id, events) do
    receive do
      {^id, event, measurements, metadata} -> flush(id, [{event, measurements, metadata} | events])
    after
      0 -> Enum.reverse(events)
    end
  end
end
