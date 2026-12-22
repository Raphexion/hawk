defmodule Hawk.JsonApi.ControllerSupport do
  @moduledoc false

  alias Hawk.JsonApi.{Document, Request, Schema}

  @json_api_parameters ["ext", "profile"]
  @accept_parameters ["ext", "profile", "q"]

  @doc false
  # `trace` names the request for `Hawk.Telemetry`.
  def request(conn, %{public?: public?} = trace, fun, opts \\ []) do
    authority = conn.assigns[:hawk_authority] || if(public?, do: Hawk.Authority.public())

    Hawk.Telemetry.span(
      :request,
      authority,
      Map.delete(trace, :public?),
      fn -> with_error_boundary(conn, fun, opts) end,
      &{%{}, %{status: &1.status, result: Hawk.Telemetry.status_result(&1.status)}}
    )
  end

  def with_error_boundary(conn, fun, opts \\ []) when is_function(fun, 0) do
    Request.validate_query_parameter_names!(conn.query_string, Keyword.get(opts, :extra_query_parameters, []))

    case negotiate_media_type(conn, presentation(conn)) do
      :ok -> fun.()
      {:error, status, body} -> json(conn, status, body)
    end
  rescue
    _error in Hawk.JsonApi.MissingAuthorityError -> unauthenticated(conn)
    error in Hawk.InputError -> json(conn, 400, bad_request(presentation(conn), error.message))
  end

  # Runs a read that uses the client's filters. Ecto validates typed operands,
  # including those of custom filters. Its message contains the full query and
  # policy values, so it must not be sent to the client.
  def client_read(fun) when is_function(fun, 0) do
    Hawk.Telemetry.client_input(fun)
  rescue
    Ecto.Query.CastError -> reraise Hawk.InputError, [message: "invalid filter value"], __STACKTRACE__
  end

  def authority!(%{assigns: %{hawk_authority: %Hawk.Authority{} = authority}}, _public?), do: authority
  def authority!(_conn, true), do: Hawk.Authority.public()
  def authority!(_conn, _public?), do: raise(Hawk.JsonApi.MissingAuthorityError)

  # Hawk does not know the host's authentication scheme, so the host adds any
  # www-authenticate header.
  defp unauthenticated(conn) do
    error = Hawk.Error.unauthenticated("Authentication is required.")
    json(conn, error.status, Hawk.Errors.to_json_api(presentation(conn), error))
  end

  def request_context(conn), do: %{locale: request_locale(conn)}

  def presentation(conn), do: conn.assigns[:hawk_api_presentation]

  def presentation(conn, resource) do
    case conn.assigns[:hawk_api_presentations] do
      presentations when is_map(presentations) ->
        Map.get(presentations, resource, resource.__hawk_resource__(:json_api))

      _missing ->
        resource.__hawk_resource__(:json_api)
    end
  end

  def json(%Plug.Conn{} = conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/vnd.api+json", nil)
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  def no_content(%Plug.Conn{} = conn), do: Plug.Conn.send_resp(conn, 204, "")

  def bad_request(presentation, message) do
    message
    |> Hawk.Error.bad_request()
    |> then(&Hawk.Errors.to_json_api(presentation, &1))
  end

  def respond({:ok, returned_model}, conn, resource, _model, status) do
    json(
      conn,
      status,
      Document.document(returned_model,
        links: true,
        authority: Map.get(conn.assigns, :hawk_authority, Hawk.Authority.public()),
        context: request_context(conn),
        presentation: presentation(conn, resource)
      )
    )
  end

  def respond(:ok, conn, _resource, _model, status), do: json(conn, status, %{data: nil})

  def respond({:not_authorized, _context} = result, conn, resource, _model, _status),
    do: json(conn, 403, Hawk.Errors.to_json_api(presentation(conn, resource), result))

  def respond({:invalid, _context} = result, conn, resource, _model, _status),
    do: json(conn, 422, Hawk.Errors.to_json_api(presentation(conn, resource), result))

  def respond({:error, _message} = result, conn, resource, _model, _status),
    do: json(conn, 500, Hawk.Errors.to_json_api(presentation(conn, resource), result))

  def read_select(resource, model, authority, fields, presentation) do
    model
    |> Schema.metadata(presentation)
    |> then(&Schema.select_fields(model, &1, authority, fields, Schema.identity_for_facade(resource)))
  end

  # Sparse fieldsets control rendering, but an explicitly requested include
  # still needs its association's owner key to load the related record.
  def include_owner_keys(fields, model, preloads) do
    owner_keys =
      Enum.map(preloads, fn preload ->
        name = if is_tuple(preload), do: elem(preload, 0), else: preload
        model.__schema__(:association, name).owner_key
      end)

    Enum.uniq(fields ++ owner_keys)
  end

  def not_found(resource) do
    name =
      resource |> Module.split() |> List.last() |> Macro.underscore() |> String.trim_trailing("s")

    %{
      errors: [
        %{status: "404", code: "not_found", title: "Not found", detail: "#{name} was not found"}
      ]
    }
  end

  defp negotiate_media_type(conn, presentation) do
    case validate_content_type(conn, presentation) do
      :ok -> validate_accept(conn, presentation)
      error -> error
    end
  end

  defp validate_content_type(conn, presentation) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [] -> :ok
      [content_type] -> validate_content_type_header(content_type, presentation)
      _multiple -> unsupported_media_type_error(presentation)
    end
  end

  defp validate_content_type_header(content_type, presentation) do
    with {:ok, "application", "vnd.api+json", params} <- Plug.Conn.Utils.media_type(content_type),
         true <- supported_params?(params, @json_api_parameters) do
      :ok
    else
      _unsupported -> unsupported_media_type_error(presentation)
    end
  end

  defp unsupported_media_type_error(presentation) do
    media_type_error(415, :unsupported_media_type, "Unsupported media type", presentation)
  end

  defp validate_accept(conn, presentation) do
    case Plug.Conn.get_req_header(conn, "accept") do
      [] ->
        :ok

      headers ->
        acceptable? =
          headers
          |> Enum.flat_map(&String.split(&1, ",", trim: true))
          |> Enum.flat_map(&json_api_media_range/1)
          |> accepts_json_api?()

        if acceptable?, do: :ok, else: media_type_error(406, :not_acceptable, "Not acceptable", presentation)
    end
  end

  defp json_api_media_range(media_range) do
    case Plug.Conn.Utils.media_type(media_range) do
      {:ok, "*", "*", params} ->
        media_range_quality(params, ["q"], 0)

      {:ok, "application", "*", params} ->
        media_range_quality(params, ["q"], 1)

      {:ok, "application", "vnd.api+json", params} ->
        media_range_quality(params, @accept_parameters, 2)

      _other ->
        []
    end
  end

  defp media_range_quality(params, supported, specificity) do
    with true <- supported_params?(params, supported),
         {:ok, quality} <- quality(params) do
      [{specificity, quality}]
    else
      _unsupported_or_invalid -> []
    end
  end

  defp accepts_json_api?([]), do: false

  defp accepts_json_api?(ranges) do
    highest_specificity = ranges |> Enum.map(&elem(&1, 0)) |> Enum.max()

    ranges
    |> Enum.filter(&(elem(&1, 0) == highest_specificity))
    |> Enum.any?(&(elem(&1, 1) > 0.0))
  end

  defp supported_params?(params, supported) do
    params
    |> Map.keys()
    |> Enum.all?(&Enum.member?(supported, &1))
  end

  defp quality(%{"q" => quality}) do
    case Float.parse(quality) do
      {value, ""} when value >= 0.0 and value <= 1.0 -> {:ok, value}
      _invalid -> :error
    end
  end

  defp quality(_params), do: {:ok, 1.0}

  defp media_type_error(status, code, title, presentation) do
    error = %Hawk.Error{status: status, code: code, title: title, detail: title}
    {:error, status, Hawk.Errors.to_json_api(presentation, error)}
  end

  defp request_locale(conn) do
    header(conn, "x-locale") || accept_language_locale(header(conn, "accept-language")) || "en"
  end

  defp header(%Plug.Conn{} = conn, name) do
    conn
    |> Plug.Conn.get_req_header(name)
    |> List.first()
  end

  defp accept_language_locale(nil), do: nil

  defp accept_language_locale(header) do
    header
    |> String.split(",")
    |> List.first()
    |> case do
      nil -> nil
      locale -> locale |> String.split(";") |> List.first() |> String.split("-") |> List.first()
    end
  end
end
