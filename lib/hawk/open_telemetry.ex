defmodule Hawk.OpenTelemetry do
  @moduledoc """
  Turns Hawk's events into OpenTelemetry spans.

  Hawk starts this itself. Spans go nowhere until the application installs an SDK
  and an exporter:

      # mix.exs
      {:opentelemetry_exporter, "~> 1.8"},
      {:opentelemetry, "~> 1.5"}

  Every application states what it wants, and `mix hawk.validate` fails until it
  does. Put it in `config/config.exs`:

      config :hawk, :tracing, true
      config :hawk, :tracing, hide: [:identity]
      config :hawk, :tracing, false

  `hide` keeps ids out of traces, see `Hawk.Telemetry`. `false` turns spans off, but
  the `:telemetry` events remain. A failure while creating a span never reaches the
  request: `:telemetry` logs it and stops calling Hawk's handler.

  Spans join the trace that is current in the process, so a Phoenix or Bandit
  instrumentation set up beside this one becomes the parent, and Ecto's query
  spans become children. Without them Hawk's spans still form a trace.

  A span is named after the event, model and operation, such as
  `hawk.write MyApp.Course update`. Its attributes are the event's metadata with a
  `hawk.` prefix, for example `hawk.role`, `hawk.result` and `hawk.denied_by`; see
  `Hawk.Telemetry`. Crashes and results of `:error` mark the span as failed.
  A denied or invalid request does not, because the application did its job.

  ## LiveView

  An open LiveView makes no web requests, so Hawk also creates a span around `mount`,
  `handle_params` and `handle_event`, in every LiveView and live component. It is
  named after the view and the event, such as `hawk.live MyAppWeb.CourseLive save`,
  and is the parent of the reads and writes that the callback makes. It has
  `hawk.view`, `hawk.operation` (the callback), `hawk.event`, `hawk.component` and
  `hawk.live_action`, and never params, the session, the address or assigns.

  The browser sends the event's name. One that is not made of at most 64 letters,
  digits, `_`, `-`, `.` and `:` is recorded as `[unknown event]`.

  LiveView announces no other callbacks. Work in `handle_info`, `start_async` and
  `assign_async` starts its own trace.

  Sampling, export and storage belong to the application's OpenTelemetry
  configuration.
  """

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
    :steps,
    :view,
    :component,
    :event,
    :live_action
  ]

  # Phoenix.LiveView emits these around its callbacks, also when Hawk is not involved.
  @live_events for event <- [
                     [:live_view, :mount],
                     [:live_view, :handle_params],
                     [:live_view, :handle_event],
                     [:live_component, :handle_event]
                   ],
                   phase <- [:start, :stop, :exception],
                   do: [:phoenix | event] ++ [phase]

  @doc """
  Starts creating spans, unless the application turned tracing off.

  Hawk calls this when it starts. Calling it again changes nothing.
  """
  @spec setup() :: :ok
  def setup do
    case validate_config() do
      :ok -> if Application.get_env(:hawk, :tracing) == false, do: :ok, else: attach()
      :missing -> attach()
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc false
  def validate_config do
    case Application.get_env(:hawk, :tracing) do
      nil -> :missing
      enabled when is_boolean(enabled) -> :ok
      [hide: names] when is_list(names) -> if Enum.all?(names, &is_atom/1), do: :ok, else: config_error()
      _invalid -> config_error()
    end
  end

  defp config_error, do: {:error, "config :hawk, :tracing must be true, false or [hide: [names]]"}

  defp attach do
    case :telemetry.attach_many(@handler_id, Hawk.Telemetry.events() ++ @live_events, &__MODULE__.handle_event/4, nil) do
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

  def handle_event([:phoenix, _kind, callback, phase], measurements, metadata, config),
    do: handle_event([:hawk, :live, phase], measurements, live_metadata(callback, metadata), config)

  # Only names. The params, session, address and assigns hold what the visitor sent.
  defp live_metadata(callback, %{socket: socket} = metadata) do
    %{
      telemetry_span_context: metadata.telemetry_span_context,
      operation: callback,
      view: socket.view,
      component: metadata[:component],
      event: event_name(metadata),
      live_action: live_action(socket.assigns),
      exception: Hawk.Telemetry.exception(metadata[:kind], metadata[:reason])
    }
  end

  # The browser sends the event's name, so it can be any value.
  defp event_name(%{event: event}) do
    if is_binary(event) and event =~ ~r/\A[\w.:-]{1,64}\z/, do: event, else: "[unknown event]"
  end

  defp event_name(_metadata), do: nil

  defp live_action(%{live_action: action}) when is_atom(action), do: action
  defp live_action(_assigns), do: nil

  defp span_name(:live, %{view: view} = metadata),
    do: "hawk.live #{inspect(view)} #{metadata.event || metadata.operation}"

  defp span_name(name, %{model: model, operation: operation}), do: "hawk.#{name} #{inspect(model)} #{operation}"
  defp span_name(name, %{operation: operation}), do: "hawk.#{name} #{operation}"

  defp attributes(metadata) do
    named = for key <- @attributes, value = attribute(metadata[key]), into: %{}, do: {:"hawk.#{key}", value}

    # Names of schema fields and scopes, so the set of atoms is bounded.
    ids = for key <- [:ids, :scopes], {name, id} <- Map.get(metadata, key, %{}), do: {:"hawk.#{key}.#{name}", id}

    named |> Map.merge(Map.new(ids)) |> put_identity(metadata[:identity])
  end

  defp outcome_attributes(measurements, metadata) do
    [
      "hawk.count": measurements[:count],
      "http.response.status_code": metadata[:status],
      "exception.type": attribute(metadata[:exception])
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp put_identity(attributes, nil), do: attributes
  defp put_identity(attributes, identity), do: Map.put(attributes, :"enduser.id", to_string(identity))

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
