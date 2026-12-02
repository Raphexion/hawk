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

  import Hawk.JsonApi.ControllerSupport, only: [not_found: 1, read_select: 5]

  alias Hawk.JsonApi.Controller, as: JsonApiController
  alias Hawk.JsonApi.Controller.Relationships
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
    resource = Keyword.fetch!(opts, :resource) |> Macro.expand(env)
    require_facade!(resource)
    model = resource.__hawk_resource__(:model)
    validate_json_api_enabled!(resource)
    public? = Keyword.get(opts, :public, false)
    reader = resource.__hawk_resource__(:reader)

    quote do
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
    with_error_boundary(conn, fn ->
      authority = authority!(conn, public?)
      presentation = ControllerSupport.presentation(conn, resource)
      fields = Request.sparse_fieldsets(params)

      select = read_select(resource, model, authority, fields, presentation)

      opts =
        params
        |> Request.request_options(reader: reader, model: model, authority: authority, presentation: presentation)
        |> Keyword.put(:authority, authority)
        |> Keyword.put(:context, request_context(conn))
        |> Keyword.put(:fields, fields)
        |> Keyword.put(:select, select)

      result = resource.page(opts)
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

  defp do_show(conn, resource, _model, id, params, public?) do
    with_error_boundary(conn, fn ->
      authority = authority!(conn, public?)
      presentation = ControllerSupport.presentation(conn, resource)
      context = request_context(conn)
      fields = Request.sparse_fieldsets(params)

      case Request.member_id!(id) do
        {:uuid, uuid} -> show_by_uuid(conn, resource, authority, context, uuid, fields, presentation)
        {:short_id, prefix} -> show_by_short_id(conn, resource, authority, context, prefix, fields, presentation)
      end
    end)
  end

  defp show_by_uuid(conn, resource, authority, context, uuid, fields, presentation) do
    identity = Hawk.JsonApi.Schema.identity_for_facade(resource)
    model = resource.__hawk_resource__(:model)
    select = read_select(resource, model, authority, fields, presentation)

    case resource.one(authority: authority, context: context, filter: %{identity => uuid}, select: select) do
      {:ok, model} ->
        json(
          conn,
          200,
          Document.document(model,
            authority: authority,
            context: context,
            links: true,
            fields: fields,
            presentation: presentation
          )
        )

      :not_found ->
        json(conn, 404, not_found(resource))
    end
  end

  defp show_by_short_id(conn, resource, authority, context, prefix, fields, presentation) do
    identity = Hawk.JsonApi.Schema.identity_for_facade(resource)
    model = resource.__hawk_resource__(:model)
    select = read_select(resource, model, authority, fields, presentation)

    case resource.all(
           authority: authority,
           context: context,
           filter: Request.short_id_filter(prefix, identity),
           page: %{size: 2},
           select: select
         ) do
      [model] ->
        json(
          conn,
          200,
          Document.document(model,
            authority: authority,
            context: context,
            links: true,
            fields: fields,
            presentation: presentation
          )
        )

      [] ->
        json(conn, 404, not_found(resource))

      [_first, _second | _rest] ->
        json(
          conn,
          400,
          ControllerSupport.bad_request(
            ControllerSupport.presentation(conn, resource),
            "id prefix #{inspect(prefix)} is ambiguous"
          )
        )
    end
  end

  defp model_module(%module{}), do: module

  defp primary_result(results, primary_model) do
    Enum.find_value(results, fn {_name, value} ->
      if is_struct(value, primary_model), do: value
    end)
  end

  @doc false
  def create(conn, resource, model, params, public? \\ false) do
    with_error_boundary(conn, fn ->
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
    with_error_boundary(conn, fn ->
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
    with_error_boundary(conn, fn ->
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
  def action(
        conn,
        resource,
        _model,
        %{"id" => id, "action" => action_name} = params,
        public? \\ false
      ) do
    do_action(conn, resource, id, action_name, params, public?)
  end

  defp do_action(conn, resource, id, action_name, params, public?) do
    with_error_boundary(conn, fn ->
      Request.validate_action_document!(params)
      authority = authority!(conn, public?)
      context = request_context(conn)
      identity = Hawk.JsonApi.Schema.identity_for_facade(resource)
      deleted = if Hawk.Actions.lifecycle_action?(resource, action_name), do: :only, else: :exclude

      case resource.one(
             authority: authority,
             context: context,
             filter: %{identity => normalize_id(id)},
             deleted: deleted
           ) do
        {:ok, existing} ->
          respond_action(conn, resource, action_name, existing, params, authority)

        :not_found ->
          json(conn, 404, not_found(resource))
      end
    end)
  end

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

  defp respond_action(conn, resource, action_name, existing, params, authority) do
    if dry_run?(params) do
      respond_action_dry_run(conn, resource, action_name, existing, Map.get(params, "meta", %{}), authority)
    else
      dispatch_action(conn, resource, action_name, existing, Map.get(params, "meta", %{}), authority)
    end
  end

  defp dispatch_action(conn, resource, action_name, existing, meta, authority) do
    case Hawk.Actions.dispatch(resource, action_name, existing, meta, authority) do
      :unknown_action ->
        json(conn, 404, action_not_found(resource, action_name))

      {:ok, results} when is_map(results) and not is_struct(results) ->
        # A two-phase Action returns a map of step name to model. Render the
        # primary resource (the one the action is anchored to) as the JSON:API
        # document; secondary effects are not inlined here.
        primary = primary_result(results, resource.__hawk_resource__(:model))
        respond({:ok, primary}, conn, resource, model_module(existing), 200)

      result ->
        respond(result, conn, resource, model_module(existing), 200)
    end
  end

  defp dry_run?(params) do
    case Map.get(params, "dry-run") do
      nil -> false
      value when value in [true, "true", "1", 1] -> true
      _ -> false
    end
  end

  defp respond_action_dry_run(conn, resource, action_name, existing, meta, authority) do
    actions_module = Hawk.Actions.actions_module(resource)

    with module when is_atom(module) and module != false <- actions_module,
         {:ok, actions} <- fetch_actions(module),
         {:ok, metadata} <- Map.fetch(actions, action_name) do
      change_fn = change_handler_fn(metadata)

      cond do
        function_exported?(module, change_fn, 3) ->
          changesets =
            apply(module, change_fn, [
              existing,
              Hawk.Actions.atomize_params(meta, metadata),
              authority
            ])

          render_dry_run(conn, changesets)

        metadata.build == nil ->
          json(
            conn,
            400,
            ControllerSupport.bad_request(
              ControllerSupport.presentation(conn, resource),
              "action #{inspect(action_name)} is run-only and does not support dry-run"
            )
          )

        true ->
          json(conn, 404, action_not_found(resource, action_name))
      end
    else
      _ -> json(conn, 404, action_not_found(resource, action_name))
    end
  end

  defp change_handler_fn(%{change_handler: handler}), do: String.to_atom("#{handler}_change")
  defp change_handler_fn(%{handler: handler}), do: String.to_atom("#{handler}_change")

  defp fetch_actions(actions_module) do
    if function_exported?(actions_module, :__hawk_actions__, 0) do
      {:ok, actions_module.__hawk_actions__()}
    else
      :error
    end
  end

  defp render_dry_run(conn, changesets) do
    errors = Enum.flat_map(changesets, &dry_run_errors/1)

    if errors == [],
      do: json(conn, 200, %{data: nil, meta: %{"dry-run": true}}),
      else: json(conn, 422, %{errors: errors})
  end

  defp dry_run_errors({step, changeset}) do
    changeset
    |> Ecto.Changeset.traverse_errors(&error_detail/1)
    |> Enum.flat_map(fn {field, messages} ->
      Enum.map(
        messages,
        &%{
          status: "422",
          code: "invalid",
          title: "Validation error",
          detail: &1,
          source: %{pointer: "/data/#{step}/#{field}"}
        }
      )
    end)
  end

  defp error_detail({message, opts}) do
    Enum.reduce(opts, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value), global: false)
    end)
  end

  defp respond({:ok, returned_model}, conn, resource, _model, status) do
    json(
      conn,
      status,
      Document.document(returned_model,
        links: true,
        authority: Map.get(conn.assigns, :hawk_authority, Hawk.Authority.public()),
        context: request_context(conn),
        presentation: ControllerSupport.presentation(conn, resource)
      )
    )
  end

  defp respond(:ok, conn, _resource, _model, status), do: json(conn, status, %{data: nil})

  defp respond({:not_authorized, _context} = result, conn, resource, _model, _status),
    do: json(conn, 403, Hawk.Errors.to_json_api(ControllerSupport.presentation(conn, resource), result))

  defp respond({:invalid, _context} = result, conn, resource, _model, _status),
    do: json(conn, 422, Hawk.Errors.to_json_api(ControllerSupport.presentation(conn, resource), result))

  defp respond({:error, _message} = result, conn, resource, _model, _status),
    do: json(conn, 500, Hawk.Errors.to_json_api(ControllerSupport.presentation(conn, resource), result))

  defp with_error_boundary(conn, fun), do: ControllerSupport.with_error_boundary(conn, fun)
  defp authority!(conn, public?), do: ControllerSupport.authority!(conn, public?)
  defp request_context(conn), do: ControllerSupport.request_context(conn)
  defp json(conn, status, body), do: ControllerSupport.json(conn, status, body)
  defp no_content(conn), do: ControllerSupport.no_content(conn)

  defp action_not_found(resource, action_name) do
    name =
      resource |> Module.split() |> List.last() |> Macro.underscore() |> String.trim_trailing("s")

    %{
      errors: [
        %{
          status: "404",
          code: "action_not_found",
          title: "Not found",
          detail: "#{action_name} is not a supported action for #{name}"
        }
      ]
    }
  end

  defp normalize_id(id), do: Request.validate_uuid!(id)
end
