defmodule Hawk.Telemetry do
  @moduledoc """
  The events Hawk emits while an application runs.

  Every operation emits `[:hawk, name, :start]` and then exactly one of
  `[:hawk, name, :stop]` or `[:hawk, name, :exception]`, through `:telemetry`.
  They nest: a JSON:API request contains the reads and writes it makes.
  `Hawk.OpenTelemetry` turns them into traces.

  | Event | Operations | Emitted around |
  | --- | --- | --- |
  | `[:hawk, :request]` | `:index`, `:show`, `:create`, `:update`, `:delete`, `:action`, `:relationship`, `:related`, `:query` | a JSON:API request |
  | `[:hawk, :read]` | `:all`, `:page`, `:one`, `:count` | a reader call, including its preloads |
  | `[:hawk, :write]` | `:create`, `:update`, `:delete`, `:restore`, `:hard_delete` | a write through a resource facade, including its permission check |
  | `[:hawk, :action]` | `:run` | a custom or lifecycle action |
  | `[:hawk, :plan]` | `:preview`, `:run` | a plan |

  ## Measurements

  `:start` has `system_time` and `monotonic_time`. The others have `duration`, in
  native time units, and `monotonic_time`. A finished read also has `count`: the
  number of rows returned, or the total for `:count`.

  ## Metadata

  All events have `:operation`, `:role` (`nil` for a request without an authority)
  and `:model`. Requests, writes and actions have `:resource`, reads have
  `:reader`, `:filters` and `:includes`, actions have `:action`, and plans have
  `:steps` instead of a model. A `:stop` event adds:

    * `:result` — `:ok`, `:not_found`, `:invalid`, `:not_authorized`,
      `:unauthenticated` (requests), `:conflict` (a plan whose effects changed since
      its review), or `:error`.
    * `:denied_by` — with `:not_authorized` on a write or action: `:policy`, or
      `:relationships` when the policy allowed the write but it refers to a record
      the caller cannot read.
    * `:invalid` — with `:invalid` on a write or action: the fields with errors.
    * `:status` — on requests, the HTTP status.

  A read that finds nothing is `:not_found`, whether the record is missing or the
  read policy hides it: Hawk filters in the query and does not know which.

  A write inside a transaction reports what the write itself returned. It may
  still be rolled back with the rest, as every write in a plan preview is.

  ## Privacy

  Events carry names, never values: no attributes, filter values, identifiers,
  scopes or error messages. An `:exception` event has `:kind`, the `:exception`
  module and a `:stacktrace` without arguments, because messages often quote data.

  The caller's identity is left out too. To add it as `:identity`:

      config :hawk, :trace_identity, true

  ## Example

      :telemetry.attach("log-denials", [:hawk, :write, :stop], &MyApp.Denials.handle/4, nil)

      def handle(_event, _measurements, %{result: :not_authorized} = metadata, _config) do
        Logger.info("denied: \#{inspect(metadata.resource)} \#{metadata.operation} by \#{metadata.role}")
      end

      def handle(_event, _measurements, _metadata, _config), do: :ok
  """

  alias Ecto.Changeset
  alias Hawk.{Authority, MutationContext}

  @names [:request, :read, :write, :action, :plan]

  @doc """
  All events, for `:telemetry.attach_many/4`.
  """
  @spec events() :: [[atom()]]
  def events, do: for(name <- @names, phase <- [:start, :stop, :exception], do: [:hawk, name, phase])

  @doc false
  # `describe` maps the result to `{measurements, metadata}` for the stop event.
  def span(name, authority, metadata, fun, describe) when name in @names and is_function(fun, 0) do
    metadata = metadata |> Map.merge(actor(authority)) |> Map.put(:telemetry_span_context, make_ref())
    started = System.monotonic_time()
    :telemetry.execute([:hawk, name, :start], %{system_time: System.system_time(), monotonic_time: started}, metadata)

    try do
      fun.()
    catch
      kind, reason ->
        failure = %{kind: kind, exception: exception(kind, reason), stacktrace: without_arguments(__STACKTRACE__)}
        finish(name, :exception, started, %{}, Map.merge(metadata, failure))
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        {measurements, outcome} = describe.(result)
        finish(name, :stop, started, measurements, Map.merge(metadata, outcome))
        result
    end
  end

  @doc false
  def write(resource, model, operation, authority, fun) do
    metadata = %{resource: resource, model: model, operation: operation}
    span(:write, authority, metadata, fun, &{%{}, outcome(&1)})
  end

  @doc false
  # Maps what a write, an action or a plan returned to a result.
  def outcome({:not_authorized, %MutationContext{meta: meta}}),
    do: %{result: :not_authorized, denied_by: Map.get(meta, :denied_by, :policy)}

  def outcome({:invalid, %MutationContext{changeset: changeset}}), do: outcome({:error, changeset})

  def outcome({:error, %Changeset{errors: errors}}),
    do: %{result: :invalid, invalid: errors |> Keyword.keys() |> Enum.uniq() |> Enum.sort()}

  def outcome({:error, %Hawk.Error{status: status}}), do: %{result: status_result(status)}
  def outcome({:error, :approval, :effects_changed, _results}), do: %{result: :conflict}
  def outcome({:error, :setup, {:not_found, _type, _id}, _results}), do: %{result: :not_found}
  def outcome({:error, :setup, _reason, _results}), do: %{result: :invalid}
  def outcome({:error, _step, :unknown_action, _results}), do: %{result: :not_found}

  def outcome({:error, _step, reason, _results}) when is_tuple(reason) and elem(reason, 0) != :ok,
    do: outcome(reason)

  def outcome({:error, _step, _reason, _results}), do: %{result: :error}
  def outcome({:error, _reason}), do: %{result: :error}
  def outcome(result) when result in [:not_found, :unknown_action], do: %{result: :not_found}
  def outcome(_success), do: %{result: :ok}

  @doc false
  def status_result(status) when status < 400, do: :ok
  def status_result(401), do: :unauthenticated
  def status_result(403), do: :not_authorized
  def status_result(404), do: :not_found
  def status_result(409), do: :conflict
  def status_result(status) when status < 500, do: :invalid
  def status_result(_status), do: :error

  defp finish(name, phase, started, measurements, metadata) do
    now = System.monotonic_time()
    measurements = Map.merge(measurements, %{duration: now - started, monotonic_time: now})
    :telemetry.execute([:hawk, name, phase], measurements, metadata)
  end

  defp actor(%Authority{role: role, identity: identity}) do
    if Application.get_env(:hawk, :trace_identity, false), do: %{role: role, identity: identity}, else: %{role: role}
  end

  defp actor(_missing), do: %{role: nil}

  defp exception(:error, reason), do: Exception.normalize(:error, reason, []).__struct__
  defp exception(_kind, _reason), do: nil

  # The top frame of a FunctionClauseError holds the arguments themselves.
  defp without_arguments(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, arguments, location} when is_list(arguments) ->
        {module, function, length(arguments), Keyword.take(location, [:file, :line])}

      {module, function, arity, location} ->
        {module, function, arity, Keyword.take(location, [:file, :line])}

      {function, arguments, location} when is_function(function) ->
        {:erlang, :apply, if(is_list(arguments), do: length(arguments), else: arguments),
         Keyword.take(location, [:file, :line])}
    end)
  end
end
