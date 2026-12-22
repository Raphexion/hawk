defmodule Hawk.JsonApi.Controller.Relationships do
  @moduledoc false

  # Owns linkage and related-resource endpoints. Parent reads and related-reader
  # policies remain separate authorization boundaries, including for counts.
  import Ecto.Query

  import Hawk.JsonApi.ControllerSupport,
    only: [
      with_error_boundary: 2,
      authority!: 2,
      request_context: 1,
      json: 3,
      not_found: 1,
      read_select: 5,
      include_owner_keys: 3
    ]

  alias Hawk.JsonApi.{ControllerSupport, Document, Request, Schema}

  @doc false
  def relationship(
        conn,
        resource,
        model,
        reader,
        %{"id" => id, "relationship" => relationship_name} = params,
        public?
      ) do
    do_relationship(conn, resource, model, reader, id, relationship_name, params, public?)
  end

  defp do_relationship(conn, resource, model, reader, id, relationship_name, params, public?) do
    with_error_boundary(conn, fn ->
      authority = authority!(conn, public?)
      reject_cursor!(params)
      presentation = ControllerSupport.presentation(conn, resource)

      with_relationship(conn, model, relationship_name, authority, presentation, fn relationship ->
        render_relationship(%{
          conn: conn,
          resource: resource,
          model: model,
          reader: reader,
          id: id,
          relationship_name: relationship_name,
          relationship: relationship,
          authority: authority,
          params: params,
          presentation: presentation
        })
      end)
    end)
  end

  @doc false
  def related(
        conn,
        resource,
        model,
        reader,
        %{"id" => id, "relationship" => relationship_name} = params,
        public?
      ) do
    do_related(conn, resource, model, reader, id, relationship_name, params, public?)
  end

  defp do_related(conn, resource, model, reader, id, relationship_name, params, public?) do
    with_error_boundary(conn, fn ->
      authority = authority!(conn, public?)
      reject_cursor!(params)
      presentation = ControllerSupport.presentation(conn, resource)
      fields = Request.sparse_fieldsets(params)

      with_relationship(conn, model, relationship_name, authority, presentation, fn relationship ->
        render_related(%{
          conn: conn,
          resource: resource,
          reader: reader,
          id: id,
          relationship_name: relationship_name,
          relationship: relationship,
          authority: authority,
          fields: fields,
          params: params,
          presentation: presentation
        })
      end)
    end)
  end

  defp render_relationship(%{model: model, relationship: relationship} = request) do
    association = model.__schema__(:association, relationship)

    if direct_to_many_association?(association) do
      render_to_many_relationship(request)
    else
      render_preloaded_relationship(request, association)
    end
  end

  defp render_preloaded_relationship(%{} = request, association) do
    %{conn: conn, resource: resource, model: model, id: id, relationship_name: relationship_name} = request
    %{relationship: relationship, authority: authority} = request
    preloads = if match?(%{cardinality: :many}, association), do: [relationship], else: []
    identity = Hawk.JsonApi.Schema.identity_for_facade(resource)
    select = read_select(resource, model, authority, %{}, request.presentation)

    case resource.one(
           authority: authority,
           context: request_context(conn),
           filter: %{identity => normalize_id(id)},
           preloads: preloads,
           select: select
         ) do
      {:ok, loaded} ->
        json(conn, 200, Document.relationship_document(loaded, relationship_name, presentation: request.presentation))

      :not_found ->
        json(conn, 404, not_found(resource))
    end
  end

  defp render_related(%{resource: resource, relationship: relationship} = request) do
    model = resource.__hawk_resource__(:model)
    association = model.__schema__(:association, relationship)

    if direct_to_many_association?(association) do
      request |> Map.put(:model, model) |> render_to_many_related()
    else
      render_preloaded_related(request, model)
    end
  end

  defp render_preloaded_related(%{} = request, model) do
    %{conn: conn, resource: resource, id: id, relationship_name: relationship_name} = request
    %{relationship: relationship, authority: authority, fields: fields} = request
    presentation = request.presentation
    identity = Hawk.JsonApi.Schema.identity_for_facade(resource)

    case resource.one(
           authority: authority,
           context: request_context(conn),
           filter: %{identity => normalize_id(id)},
           preloads: [relationship],
           select:
             resource
             |> read_select(model, authority, fields, presentation)
             |> include_owner_keys(model, [relationship])
         ) do
      {:ok, model} ->
        json(
          conn,
          200,
          Document.related_document(model, relationship_name,
            authority: authority,
            fields: fields,
            presentation: presentation
          )
        )

      :not_found ->
        json(conn, 404, not_found(resource))
    end
  end

  defp direct_to_many_association?(%Ecto.Association.Has{cardinality: :many}), do: true
  defp direct_to_many_association?(_association), do: false

  defp render_to_many_relationship(%{} = request) do
    %{conn: conn, resource: resource, model: model, id: id, authority: authority} = request

    case fetch_parent(resource, model, id, authority, request_context(conn), request.presentation) do
      {:ok, parent} ->
        request = Map.put(request, :parent, parent)
        related = load_to_many_related(request, :linkage, %{})
        json(conn, 200, linkage_document(parent, model, request.relationship_name, related, request.presentation))

      :not_found ->
        json(conn, 404, not_found(resource))
    end
  end

  defp render_to_many_related(%{} = request) do
    %{conn: conn, resource: resource, model: model, id: id, relationship: relationship} = request
    %{authority: authority, fields: fields} = request

    case fetch_parent(resource, model, id, authority, request_context(conn), request.presentation) do
      {:ok, parent} ->
        related = request |> Map.put(:parent, parent) |> load_to_many_related(:resource, fields)

        document_opts =
          [
            authority: authority,
            context: request_context(conn),
            page: related.page,
            fields: fields,
            links: true,
            self: related_collection_path(model, relationship, request.presentation),
            presentation: request.presentation
          ]
          |> maybe_put_related_total_count(related)

        document = Document.document(related.models, document_opts)

        json(conn, 200, document)

      :not_found ->
        json(conn, 404, not_found(resource))
    end
  end

  defp fetch_parent(resource, model, id, authority, context, presentation) do
    identity = Hawk.JsonApi.Schema.identity_for_facade(resource)

    resource.one(
      authority: authority,
      context: context,
      filter: %{identity => normalize_id(id)},
      select: read_select(resource, model, authority, %{}, presentation)
    )
  end

  defp load_to_many_related(%{} = request, mode, fields) do
    %{model: model, reader: reader, parent: parent, relationship: relationship} = request
    %{authority: authority, params: params} = request
    association = model.__schema__(:association, relationship)
    related_reader = related_reader!(reader, model, relationship)
    related_model = association.related
    request_opts = related_request_options(params, related_reader, related_model, authority, request.presentation)
    page = request_opts |> Keyword.get(:page, %{}) |> normalize_related_page(related_reader)
    sort = Keyword.get(request_opts, :sort, related_default_sort(related_reader))
    select = related_select(mode, related_model, authority, fields, request.presentation)

    base_query =
      parent
      |> Ecto.assoc(relationship)
      |> from(as: :root)
      |> related_reader.preload_query(authority)

    query =
      base_query
      |> apply_related_select(select)
      |> apply_related_sort(sort)
      |> apply_related_offset(page)
      |> apply_related_limit(page)

    %{
      models: ControllerSupport.client_read(fn -> related_reader.repo().all(query) end),
      page: page,
      total_count: related_total_count(base_query, related_reader, page)
    }
  end

  defp related_total_count(query, reader, %{total: true}) do
    query
    |> exclude(:order_by)
    |> reader.repo().aggregate(:count, :id)
  end

  defp related_total_count(_query, _reader, _page), do: nil

  defp maybe_put_related_total_count(opts, %{total_count: nil}), do: opts

  defp maybe_put_related_total_count(opts, %{total_count: total_count}),
    do: Keyword.put(opts, :total_count, total_count)

  defp related_request_options(params, reader, model, authority, presentation) do
    params
    |> Map.take(["page", "page_number", "page_size", "sort"])
    |> Request.request_options(reader: reader, model: model, authority: authority, presentation: presentation)
  end

  defp related_reader!(reader, model, relationship) do
    declared_reader =
      if Code.ensure_loaded?(reader) and function_exported?(reader, :preload_readers, 0) do
        Map.get(reader.preload_readers(), relationship)
      end

    declared_reader || association_reader!(model, relationship)
  end

  defp association_reader!(model, relationship) do
    if function_exported?(model, :__hawk_association_reader__, 1) do
      case model.__hawk_association_reader__(relationship) do
        {:ok, reader} -> reader
        :error -> raise ArgumentError, "relationship #{inspect(relationship)} has no Hawk reader"
      end
    else
      raise ArgumentError, "relationship #{inspect(relationship)} has no Hawk reader"
    end
  end

  defp normalize_related_page(page, reader) do
    page
    |> apply_related_default_page_size(reader_default_page_size(reader))
    |> enforce_related_max_page_size!(reader_max_page_size(reader))
  end

  defp reader_default_page_size(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :default_page_size, 0),
      do: reader.default_page_size(),
      else: 100
  end

  defp reader_max_page_size(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :max_page_size, 0),
      do: reader.max_page_size(),
      else: 100
  end

  defp related_default_sort(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :default_sort, 0),
      do: reader.default_sort(),
      else: [asc: :id]
  end

  defp apply_related_default_page_size(%{size: nil} = page, default_page_size),
    do: apply_related_default_page_size(Map.delete(page, :size), default_page_size)

  defp apply_related_default_page_size(page, nil), do: page
  defp apply_related_default_page_size(%{size: _size} = page, _default_page_size), do: page
  defp apply_related_default_page_size(page, default_page_size), do: Map.put(page, :size, default_page_size)

  defp enforce_related_max_page_size!(%{size: nil} = page, _max_page_size), do: page
  defp enforce_related_max_page_size!(page, nil), do: page

  defp enforce_related_max_page_size!(%{size: size} = page, max_page_size)
       when is_integer(size) and is_integer(max_page_size) and size <= max_page_size,
       do: page

  defp enforce_related_max_page_size!(%{size: size}, max_page_size) do
    raise Hawk.InputError, "page size #{inspect(size)} exceeds maximum #{inspect(max_page_size)}"
  end

  defp related_select(:linkage, model, _authority, _fields, _presentation), do: [Schema.identity(model)]

  defp related_select(:resource, model, authority, fields, presentation) do
    model
    |> Schema.metadata(presentation)
    |> then(&Schema.select_fields(model, &1, authority, fields, Schema.identity(model)))
  end

  defp apply_related_select(query, fields), do: select(query, [root: row], struct(row, ^fields))

  defp apply_related_sort(query, sort) do
    Enum.reduce(sort, query, fn {dir, column}, query ->
      order_by(query, [root: row], [{^dir, field(row, ^column)}])
    end)
  end

  defp apply_related_offset(query, page) when not is_map_key(page, :number), do: query
  defp apply_related_offset(query, %{number: nil}), do: query
  defp apply_related_offset(query, %{number: 1}), do: query

  defp apply_related_offset(query, %{number: number, size: size})
       when is_integer(number) and number > 1 and is_integer(size) and size >= 0 do
    offset(query, ^((number - 1) * size))
  end

  defp apply_related_offset(_query, %{number: number}) do
    raise Hawk.InputError, "page number must be a positive integer, got: #{inspect(number)}"
  end

  defp apply_related_limit(query, %{size: nil}), do: query
  defp apply_related_limit(query, %{size: size}) when is_integer(size) and size >= 0, do: limit(query, ^size)

  defp apply_related_limit(_query, %{size: size}) do
    raise Hawk.InputError, "page size must be a non-negative integer, got: #{inspect(size)}"
  end

  defp linkage_document(parent, model, relationship_name, related, presentation) do
    data =
      Enum.map(related.models, fn model ->
        %{type: Schema.metadata(model, presentation).type, id: to_string(Map.get(model, Schema.identity(model)))}
      end)

    page = related_page_meta(related.page, length(data), related.total_count)

    %{
      links: relationship_links(parent, model, relationship_name, presentation),
      data: data,
      meta: %{page: page}
    }
  end

  defp related_page_meta(page, count, nil) do
    %{size: Map.get(page, :size), number: Map.get(page, :number, 1), count: count}
  end

  defp related_page_meta(page, count, total_count) do
    page
    |> related_page_meta(count, nil)
    |> Map.put(:total_count, total_count)
  end

  defp relationship_links(parent, model, relationship_name, presentation) do
    base =
      "/" <> Schema.metadata(model, presentation).type <> "/" <> to_string(Map.get(parent, Schema.identity(model)))

    %{
      self: base <> "/relationships/" <> relationship_name,
      related: base <> "/" <> relationship_name
    }
  end

  defp related_collection_path(model, relationship, presentation) do
    association = model.__schema__(:association, relationship)
    "/" <> Schema.metadata(association.related, presentation).type
  end

  defp with_relationship(conn, model, relationship_name, authority, presentation, fun) do
    json_api = Schema.metadata(model, presentation)

    case Schema.relationship_mapping(json_api, relationship_name) do
      {:ok, {name, source}} ->
        if Schema.visible_field?(json_api, name, authority) do
          fun.(source)
        else
          json(conn, 404, relationship_not_found(relationship_name))
        end

      :error ->
        json(conn, 404, relationship_not_found(relationship_name))
    end
  end

  defp relationship_not_found(relationship_name) do
    %{
      errors: [
        %{
          status: "404",
          code: "not_found",
          title: "Not found",
          detail: "relationship #{inspect(relationship_name)} was not found"
        }
      ]
    }
  end

  defp normalize_id(id), do: Request.validate_uuid!(id)

  defp reject_cursor!(%{"page" => %{"after" => cursor}}) when not is_nil(cursor) do
    raise Hawk.InputError, "relationship endpoints do not support page[after]; use page[number] instead"
  end

  defp reject_cursor!(_params), do: :ok
end
