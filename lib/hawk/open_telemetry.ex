defmodule Hawk.OpenTelemetry do
  @moduledoc """
  Turns Hawk's events into OpenTelemetry spans.

  Add the OpenTelemetry API, an SDK and an exporter to your application, and call
  `setup/0` when it starts:

      # mix.exs
      {:opentelemetry_api, "~> 1.4"},
      {:opentelemetry, "~> 1.5"},
      {:opentelemetry_exporter, "~> 1.8"}

      # application.ex
      def start(_type, _args) do
        Hawk.OpenTelemetry.setup()
        ...
      end

  Spans join the trace that is current in the process, so a Phoenix or Bandit
  instrumentation set up beside this one becomes the parent, and Ecto's query
  spans become children. Without them Hawk's spans still form a trace.

  A span is named after the event, model and operation, such as
  `hawk.write MyApp.Course update`. Its attributes are the event's metadata with a
  `hawk.` prefix, for example `hawk.role`, `hawk.result` and `hawk.denied_by`; see
  `Hawk.Telemetry`. Crashes and results of `:error` mark the span as failed.
  A denied or invalid request does not, because the application did its job.

  Sampling, export and storage belong to the application's OpenTelemetry
  configuration.
  """

  # The API is an optional dependency, so Hawk compiles without it.
  @compile {:no_warn_undefined, [:opentelemetry, :otel_ctx, :otel_span, :otel_tracer]}

  @handler_id "hawk-open-telemetry"
  @spans {__MODULE__, :spans}
  @attributes [
    :resource,
    :reader,
    :model,
    :operation,
    :role,
    :result,
    :denied_by,
    :invalid,
    :action,
    :filters,
    :includes,
    :steps
  ]

  @doc """
  Starts creating spans. Calling it again changes nothing.
  """
  @spec setup() :: :ok
  def setup do
    unless Code.ensure_loaded?(:otel_tracer) do
      raise "Hawk.OpenTelemetry needs the :opentelemetry_api dependency"
    end

    case :telemetry.attach_many(@handler_id, Hawk.Telemetry.events(), &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc """
  Stops creating spans.
  """
  @spec teardown() :: :ok
  def teardown do
    _not_found_or_ok = :telemetry.detach(@handler_id)
    :ok
  end

  @doc false
  def handle_event([:hawk, name, :start], _measurements, metadata, _config) do
    tracer = :opentelemetry.get_tracer(:hawk)
    span = :otel_tracer.start_span(tracer, span_name(name, metadata), %{attributes: attributes(metadata)})
    token = :otel_ctx.attach(:otel_tracer.set_current_span(:otel_ctx.get_current(), span))
    Process.put(@spans, [{metadata.telemetry_span_context, span, token} | Process.get(@spans, [])])
  end

  def handle_event([:hawk, _name, phase], measurements, metadata, _config) do
    id = metadata.telemetry_span_context

    # Nothing matches when setup/0 ran while the operation was in progress.
    case Process.get(@spans, []) do
      [{^id, span, token} | rest] ->
        Process.put(@spans, rest)
        :otel_span.set_attributes(span, Map.merge(attributes(metadata), outcome_attributes(measurements, metadata)))
        if phase == :exception or metadata[:result] == :error, do: :otel_span.set_status(span, :error, "")
        :otel_span.end_span(span)
        :otel_ctx.detach(token)

      _other ->
        :ok
    end
  end

  defp span_name(name, %{model: model, operation: operation}), do: "hawk.#{name} #{inspect(model)} #{operation}"
  defp span_name(name, %{operation: operation}), do: "hawk.#{name} #{operation}"

  defp attributes(metadata) do
    for key <- @attributes, value = attribute(metadata[key]), into: %{}, do: {:"hawk.#{key}", value}
  end

  defp outcome_attributes(measurements, metadata) do
    [
      "hawk.count": measurements[:count],
      "http.response.status_code": metadata[:status],
      "exception.type": attribute(metadata[:exception]),
      "enduser.id": identity(metadata[:identity])
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp identity(nil), do: nil
  defp identity(identity) when is_binary(identity), do: identity
  defp identity(identity), do: inspect(identity)

  defp attribute(nil), do: nil
  defp attribute(value) when is_binary(value) or is_integer(value), do: value
  defp attribute(values) when is_list(values), do: Enum.map(values, &attribute/1)

  defp attribute(value) when is_atom(value) do
    case Atom.to_string(value) do
      "Elixir." <> _module -> inspect(value)
      name -> name
    end
  end
end
