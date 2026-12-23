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

  Invalid input raised as `Hawk.InputError` is a `:stop` with the result `:invalid`,
  not an `:exception`.

  A read that finds nothing is `:not_found`, whether the record is missing or the
  read policy hides it: Hawk filters in the query and does not know which.

  A write inside a transaction reports what the write itself returned. It may
  still be rolled back with the rest, as every write in a plan preview is.

  Every event can also have:

    * `:ids` — the record's primary key and `belongs_to` keys. A read reports the
      ids it filtered on when it finds nothing, and a refused write the ids it
      proposed.
    * `:identity` and `:scopes` — who called, and the ids that limit their reach.

  A finished request repeats the `:ids`, `:denied_by` and `:invalid` of the work
  done on its own model, so one event is enough to see what happened.

  ## Privacy

  Events carry names and ids, never other values: no attributes, filter values or
  error messages. An `:exception` event has `:kind`, the `:exception` module and a
  `:stacktrace` without arguments, because messages often quote data.

  Hawk takes ids from the schema instead of guessing from names: a `payment_id`
  field that is not a `belongs_to` key is left out. An id must also be an integer or
  a UUID, so natural keys such as emails stay out. Scopes have no schema, so only
  those named `*_id` count.

  To hide a model's own ids, name them on the model. Hiding `:id` also hides every
  foreign key that points at it:

      use Hawk.Model, hide_from_traces: [:id]

  In a plain `Ecto.Schema`, a field with `redact: true` is hidden the same way. To
  hide a name everywhere, or the caller:

      config :hawk, :tracing, hide: [:identity, :scopes, :student_id]

  Ids still point at people. Limit who can read traces and how long they are kept.

  ## Example

      :telemetry.attach("log-denials", [:hawk, :write, :stop], &MyApp.Denials.handle/4, nil)

      def handle(_event, _measurements, %{result: :not_authorized} = metadata, _config) do
        Logger.info("denied: \#{inspect(metadata.resource)} \#{metadata.operation} by \#{metadata.role}")
      end

      def handle(_event, _measurements, _metadata, _config), do: :ok
  """

  alias Ecto.Changeset
  alias Hawk.{Authority, MutationContext}
  alias Hawk.Telemetry.Ids

  @names [:request, :read, :write, :action, :plan]
  @request {__MODULE__, :request}
  @client_input {__MODULE__, :client_input}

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

    outer = if name == :request, do: Process.put(@request, %{model: metadata.model})

    try do
      fun.()
    catch
      kind, reason ->
        if invalid_input?(reason) do
          finish(name, :stop, started, %{}, Map.put(metadata, :result, :invalid))
        else
          failure = %{kind: kind, exception: exception(kind, reason), stacktrace: without_arguments(__STACKTRACE__)}
          finish(name, :exception, started, %{}, Map.merge(metadata, failure))
        end

        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        {measurements, outcome} = describe.(result)
        finish(name, :stop, started, measurements, merge_outcome(metadata, outcome))
        result
    after
      if name == :request, do: restore_request(outer)
    end
  end

  @doc false
  # Marks reads that use a client's filters, where a value of the wrong type is
  # the client's mistake. Anywhere else it is a bug in the application.
  def client_input(fun) do
    Process.put(@client_input, true)
    fun.()
  after
    Process.delete(@client_input)
  end

  # Invalid input is an answer to the caller, not a crash.
  defp invalid_input?(%Hawk.InputError{}), do: true
  defp invalid_input?(%Ecto.Query.CastError{}), do: Process.get(@client_input, false)
  defp invalid_input?(_reason), do: false

  @doc false
  # The ids of a record, as events carry them.
  defdelegate ids(model), to: Ids, as: :record

  @doc false
  def write(resource, model, operation, record, authority, fun) do
    metadata = %{resource: resource, model: model, operation: operation, ids: ids(record)}
    span(:write, authority, metadata, fun, &{%{}, outcome(&1)})
  end

  @doc false
  # Maps what a write, an action or a plan returned to a result.
  def outcome({:not_authorized, %MutationContext{meta: meta, changeset: changeset}}),
    do: %{result: :not_authorized, denied_by: Map.get(meta, :denied_by, :policy), ids: proposed_ids(changeset)}

  def outcome({:invalid, %MutationContext{changeset: changeset}}), do: outcome({:error, changeset})

  def outcome({:error, %Changeset{errors: errors} = changeset}) do
    %{
      result: :invalid,
      invalid: errors |> Keyword.keys() |> Enum.uniq() |> Enum.sort(),
      ids: proposed_ids(changeset)
    }
  end

  def outcome({:not_authorized, _reason}), do: %{result: :not_authorized}
  def outcome({:invalid, _reason}), do: %{result: :invalid}
  def outcome({:ok, %_module{} = model}), do: %{result: :ok, ids: ids(model)}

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

  # What came back is newer than what was asked for, but may be partly loaded.
  defp merge_outcome(%{ids: asked} = metadata, %{ids: found} = outcome),
    do: metadata |> Map.merge(outcome) |> Map.put(:ids, Map.merge(asked, found))

  defp merge_outcome(metadata, outcome), do: Map.merge(metadata, outcome)

  @doc false
  def status_result(status) when status < 400, do: :ok
  def status_result(401), do: :unauthenticated
  def status_result(403), do: :not_authorized
  def status_result(404), do: :not_found
  def status_result(409), do: :conflict
  def status_result(status) when status < 500, do: :invalid
  def status_result(_status), do: :error

  defp proposed_ids(changeset), do: changeset |> Changeset.apply_changes() |> ids()

  # A request answers for the work done on its own model: the first ids seen name
  # the record it is about, and the last refusal is the one it returned.
  defp finish(:request, phase, started, measurements, metadata) do
    seen = Process.get(@request, %{})
    reason = Map.take(seen, Map.get(%{not_authorized: [:denied_by], invalid: [:invalid]}, metadata[:result], []))
    metadata = metadata |> Map.merge(reason) |> Map.put(:ids, Map.get(seen, :ids, %{}))
    emit(:request, phase, started, measurements, metadata)
  end

  defp finish(name, phase, started, measurements, metadata) do
    with %{model: model} = seen <- Process.get(@request), true <- metadata[:model] == model do
      ids = Map.merge(metadata.ids, Map.get(seen, :ids, %{}))
      Process.put(@request, seen |> Map.merge(Map.take(metadata, [:denied_by, :invalid])) |> Map.put(:ids, ids))
    end

    emit(name, phase, started, measurements, metadata)
  end

  defp restore_request(nil), do: Process.delete(@request)
  defp restore_request(outer), do: Process.put(@request, outer)

  defp emit(name, phase, started, measurements, metadata) do
    now = System.monotonic_time()
    measurements = Map.merge(measurements, %{duration: now - started, monotonic_time: now})
    :telemetry.execute([:hawk, name, phase], measurements, metadata)
  end

  defp actor(%Authority{role: role, identity: identity, scopes: scopes}),
    do: Map.put(Ids.caller(identity, scopes), :role, role)

  defp actor(_missing), do: %{role: nil}

  @doc false
  def exception(:error, reason), do: Exception.normalize(:error, reason, []).__struct__
  def exception(_kind, _reason), do: nil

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
