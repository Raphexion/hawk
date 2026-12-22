defmodule Hawk.JsonApi.Controller do
  @moduledoc """
  Phoenix controller helpers for Hawk JSON:API resources.

  Hawk runs behind Phoenix controllers and renders responses through `Plug.Conn`
  directly with the exact `application/vnd.api+json` content type. JSON:API does
  not permit a `charset` media-type parameter. Explicit request `Content-Type`
  values must be JSON:API with only `ext`/`profile` parameters; incompatible
  values return `415`. `Accept` must allow JSON:API (directly or by wildcard),
  otherwise Hawk returns `406`.
  """

  import Hawk.JsonApi.ControllerSupport, only: [include_owner_keys: 3, not_found: 1, read_select: 5, respond: 5]

  alias Hawk.JsonApi.Controller, as: JsonApiController
  alias Hawk.JsonApi.Controller.{Actions, Relationships}
  alias Hawk.JsonApi.{ControllerSupport, Document, Request}

  @doc """
  Generates a Phoenix JSON:API controller for a Hawk resource.

  Emits `index/2`, `show/2`, `create/2`, `update/2`, `delete/2`,
  `relationship/2`, `related/2`, plus `hawk_action/2` for custom action
  dispatch. The writer is a required sibling for every Hawk
  resource, so the create/update/delete actions are always generated; writes
  are gated by the policy, not by the controller shape.

  ## Options

    * `:resource` (required) — the `Hawk.Resource` facade. The backing model is
      resolved from the facade.
    * `:public` — allow public (anonymous) read access (default `false`).
  """
  defmacro __using__(opts) do
    env = __CALLER__
    resource = Keyword.fetch!(opts, :resource) |> Hawk.RuntimeAlias.expand(env)
    require_facade!(resource)
    validate_json_api_enabled!(resource)
    public? = Keyword.get(opts, :public, false)

    # Ask the facade for its model and reader when a request arrives, rather
    # than baking them in: the controller then needs only the facade's exports
    # (the `require` below) and does not recompile with every model it reaches.
    model = quote do: unquote(resource).__hawk_resource__(:model)
    reader = quote do: unquote(resource).__hawk_resource__(:reader)

    quote do
      require unquote(resource)
      use Phoenix.Controller, formats: []

      def index(conn, params) do
        JsonApiController.index(
          conn,
          unquote(resource),
          unquote(model),
          unquote(reader),
          params,
          unquote(public?)
        )
      end

      def show(conn, params) do
        JsonApiController.show(
          conn,
          unquote(resource),
          unquote(model),
          params,
          unquote(public?)
        )
      end

      unquote(quote_writer_actions(resource, model, public?))
      unquote(quote_custom_action(resource, model, public?))

      def relationship(conn, params) do
        JsonApiController.relationship(
          conn,
          unquote(resource),
          unquote(model),
          unquote(reader),
          params,
          unquote(public?)
        )
      end

      def related(conn, params) do
        JsonApiController.related(
          conn,
          unquote(resource),
          unquote(model),
          unquote(reader),
          params,
          unquote(public?)
        )
      end
    end
  end

  defp require_facade!(resource) do
    case Code.ensure_compiled(resource) do
      {:module, ^resource} ->
        if function_exported?(resource, :__hawk_resource__, 1) do
          :ok
        else
          raise ArgumentError,
                "Hawk JSON:API controller resource #{inspect(resource)} must be a Hawk.Resource facade"
        end

      _ ->
        raise ArgumentError,
              "Hawk JSON:API controller resource #{inspect(resource)} is not available"
    end
  end

  defp quote_writer_actions(resource, model, public?) do
    quote do
      def create(conn, params) do
        JsonApiController.create(
          conn,
          unquote(resource),
          unquote(model),
          params,
          unquote(public?)
        )
      end

      def update(conn, params) do
        JsonApiController.update(
          conn,
          unquote(resource),
          unquote(model),
          params,
          unquote(public?)
        )
      end

      def delete(conn, params) do
        JsonApiController.delete(
          conn,
          unquote(resource),
          unquote(model),
          params,
          unquote(public?)
        )
      end
    end
  end

  defp quote_custom_action(resource, model, public?) do
    quote do
      def hawk_action(conn, params) do
        JsonApiController.action(
          conn,
          unquote(resource),
          unquote(model),
          params,
          unquote(public?)
        )
      end
    end
  end

  defp validate_json_api_enabled!(resource) do
    if resource.__hawk_resource__(:json_api) == false do
      raise ArgumentError,
            "Hawk JSON:API controller resource #{inspect(resource)} has json_api disabled"
    end
  end

  @doc false
  def index(conn, resource, model, reader, params, public? \\ false) do
    trace = %{resource: resource, model: model, operation: :index, public?: public?}

    ControllerSupport.request(conn, trace, fn ->
      authority = authority!(conn, public?)
      presentation = ControllerSupport.presentation(conn, resource)
      fields = Request.sparse_fieldsets(params)

      opts =
        params
        |> Request.request_options(reader: reader, model: model, authority: authority, presentation: presentation)
        |> Keyword.put(:authority, authority)
        |> Keyword.put(:context, request_context(conn))
        |> Keyword.put(:fields, fields)

      select =
        resource
        |> read_select(model, authority, fields, presentation)
        |> include_owner_keys(model, Keyword.get(opts, :preloads, []))

      opts = Keyword.put(opts, :select, select)

      result = ControllerSupport.client_read(fn -> resource.page(opts) end)
      models = result.entries
      page = result.page

      document_opts =
        [
          authority: authority,
          preloads: Keyword.get(opts, :preloads, []),
          context: Keyword.get(opts, :context, %{}),
          page: page,
          fields: fields,
          has_more: result.has_more?,
          next_cursor: result.next_cursor,
          presentation: presentation
        ]
        |> maybe_put_total_count(resource, opts, result)

      document = Document.document(models, document_opts)

      json(conn, 200, document)
    end)
  end

  @doc false
  def show(conn, resource, model, %{"id" => id} = params, public? \\ false) do
    do_show(conn, resource, model, id, params, public?)
  end

  defp do_show(conn, resource, model, id, params, public?) do
    trace = %{resource: resource, model: model, operation: :show, public?: public?}

    ControllerSupport.request(conn, trace, fn ->
      authority = authority!(conn, public?)
      presentation = ControllerSupport.presentation(conn, resource)
      context = request_context(conn)
      fields = Request.sparse_fieldsets(params)
      reader = resource.__hawk_resource__(:reader)

      opts =
        params
        |> Map.take(["include"])
        |> Request.request_options(
          reader: reader,
          model: model,
          authority: authority,
          presentation: presentation
        )
        |> Keyword.put(:authority, authority)
        |> Keyword.put(:context, context)
        |> Keyword.put(:fields, fields)

      document_opts = opts |> Keyword.put(:links, true) |> Keyword.put(:presentation, presentation)

      select =
        resource
        |> read_select(model, authority, fields, presentation)
        |> include_owner_keys(model, Keyword.get(opts, :preloads, []))

      read_opts = Keyword.put(opts, :select, select)

      case fetch_member(resource, Request.member_id!(id), read_opts) do
        {:ok, model} ->
          json(conn, 200, Document.document(model, document_opts))

        :not_found ->
          json(conn, 404, not_found(resource))

        {:ambiguous, prefix} ->
          json(
            conn,
            400,
            ControllerSupport.bad_request(presentation, "id prefix #{inspect(prefix)} is ambiguous")
          )
      end
    end)
  end

  defp fetch_member(resource, {:uuid, uuid}, opts) do
    identity = Hawk.JsonApi.Schema.identity_for_facade(resource)
    resource.one(Keyword.put(opts, :filter, %{identity => uuid}))
  end

  defp fetch_member(resource, {:short_id, prefix}, opts) do
    identity = Hawk.JsonApi.Schema.identity_for_facade(resource)

    opts =
      opts
      |> Keyword.put(:filter, Request.short_id_filter(prefix, identity))
      |> Keyword.put(:page, %{size: 2})

    case resource.all(opts) do
      [model] -> {:ok, model}
      [] -> :not_found
      [_first, _second | _rest] -> {:ambiguous, prefix}
    end
  end

  defp model_module(%module{}), do: module

  @doc false
  def create(conn, resource, model, params, public? \\ false) do
    trace = %{resource: resource, model: model, operation: :create, public?: public?}

    ControllerSupport.request(conn, trace, fn ->
      authority = authority!(conn, public?)
      presentation = ControllerSupport.presentation(conn, resource)

      Request.validate_document!(params, model, :creatable, presentation: presentation)

      params
      |> Request.attributes(model, :creatable, presentation: presentation)
      |> resource.create(authority)
      |> respond(conn, resource, model, 201)
    end)
  end

  @doc false
  def update(conn, resource, model, %{"id" => id} = params, public? \\ false) do
    do_update(conn, resource, model, id, params, public?)
  end

  defp do_update(conn, resource, model, id, params, public?) do
    trace = %{resource: resource, model: model, operation: :update, public?: public?}

    ControllerSupport.request(conn, trace, fn ->
      authority = authority!(conn, public?)
      presentation = ControllerSupport.presentation(conn, resource)
      context = request_context(conn)
      identity = Hawk.JsonApi.Schema.identity_for_facade(resource)

      path_id = normalize_id(id)

      case resource.one(authority: authority, context: context, filter: %{identity => path_id}) do
        {:ok, existing} ->
          Request.validate_document!(params, model, :updatable, path_id: path_id, presentation: presentation)

          params
          |> Request.attributes(model, :updatable, presentation: presentation)
          |> then(&resource.update(existing, &1, authority))
          |> respond(conn, resource, model, 200)

        :not_found ->
          json(conn, 404, not_found(resource))
      end
    end)
  end

  @doc false
  def delete(conn, resource, _model, %{"id" => id}, public? \\ false) do
    do_delete(conn, resource, id, public?)
  end

  defp do_delete(conn, resource, id, public?) do
    trace = %{resource: resource, model: resource.__hawk_resource__(:model), operation: :delete, public?: public?}

    ControllerSupport.request(conn, trace, fn ->
      authority = authority!(conn, public?)
      context = request_context(conn)
      identity = Hawk.JsonApi.Schema.identity_for_facade(resource)

      case resource.one(authority: authority, context: context, filter: %{identity => normalize_id(id)}) do
        {:ok, existing} -> respond_delete(conn, resource, existing, authority)
        :not_found -> json(conn, 404, not_found(resource))
      end
    end)
  end

  defp respond_delete(conn, resource, existing, authority) do
    case resource.delete(existing, authority) do
      {:ok, _deleted} -> no_content(conn)
      :ok -> no_content(conn)
      result -> respond(result, conn, resource, model_module(existing), 200)
    end
  end

  @doc false
  defdelegate action(conn, resource, model, params, public? \\ false), to: Actions

  @doc false
  defdelegate relationship(conn, resource, model, reader, params, public? \\ false), to: Relationships

  @doc false
  defdelegate related(conn, resource, model, reader, params, public? \\ false), to: Relationships

  defp maybe_put_total_count(document_opts, _resource, _opts, %{
         page: %{total: true},
         total_count: total_count
       })
       when is_integer(total_count) do
    Keyword.put(document_opts, :total_count, total_count)
  end

  defp maybe_put_total_count(
         document_opts,
         resource,
         opts,
         %{entries: entries, has_more?: false, page: %{total: true} = page}
       ) do
    total_count =
      if Map.get(page, :number, 1) == 1 and is_nil(Map.get(page, :after)) do
        length(entries)
      else
        resource.count(opts)
      end

    Keyword.put(document_opts, :total_count, total_count)
  end

  defp maybe_put_total_count(document_opts, resource, opts, %{page: %{total: true}}) do
    Keyword.put(document_opts, :total_count, resource.count(opts))
  end

  defp maybe_put_total_count(document_opts, _resource, _opts, _result), do: document_opts

  defp authority!(conn, public?), do: ControllerSupport.authority!(conn, public?)
  defp request_context(conn), do: ControllerSupport.request_context(conn)
  defp json(conn, status, body), do: ControllerSupport.json(conn, status, body)
  defp no_content(conn), do: ControllerSupport.no_content(conn)

  defp normalize_id(id), do: Request.validate_uuid!(id)
end
