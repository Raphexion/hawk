defmodule Hawk.Plans.Spec do
  @moduledoc """
  Renders the resource-shaped plan operation manifest.

  This is a second renderer over `Hawk.JsonApi.Routes` + `Hawk.Actions`, sitting
  alongside `Hawk.OpenApi`. Where OpenAPI projects the resource surface to HTTP
  paths and operations, `Hawk.Plans.Spec` projects the same surface to
  resource-shaped plan ops an AI can compose into a batch and a human can review.

  The spec lists, per resource (by JSON:API `type`), the ops a plan can use:

    * `:read` — with the reader's filters and sorts, for finding affected records
    * `:create` / `:update` / `:delete` — with creatable/updatable attrs and
      relationships by external name. In a plan, a relationship's value is the id
      of the related record, or null.
    * `:action` — one per declared action, with name, doc, and params (the
      JSON:API `meta` wrapper already unwrapped)

  The ops are the ones `Hawk.JsonApi.Routes` generates routes for: resources with
  `json_api: false` are omitted, a `write(:never)` policy leaves only `:read`, and
  an adapter's `operations/1` restricts them further. `Hawk.Plans` rejects any op,
  attribute, relationship or param that is not in this spec.

  """

  alias Hawk.Actions
  alias Hawk.JsonApi.Schema

  @doc """
  Renders the plan operation manifest for the given resources.

  Resources are Hawk.Resource facades. Resources with `json_api: false` are
  omitted. The manifest is keyed by JSON:API `type`.
  """
  @spec spec([module()], keyword()) :: map()
  def spec(resources, opts \\ []) when is_list(resources) and is_list(opts) do
    resources
    |> Enum.map(&normalize_resource/1)
    |> Enum.reject(&is_nil/1)
    # The first resource with a type wins, as in `Hawk.Plans.Registry`.
    |> Enum.reduce(%{}, &Map.put_new(&2, &1.json_api.type, resource_ops(&1)))
    |> then(fn resources_map -> %{resources: resources_map} end)
  end

  defp normalize_resource(module) when is_atom(module) do
    Code.ensure_compiled(module)

    if function_exported?(module, :__hawk_resource__, 1) do
      case module.__hawk_resource__(:json_api) do
        false ->
          nil

        json_api ->
          %{
            resource: module,
            reader: module.__hawk_resource__(:reader),
            json_api: Schema.metadata(json_api),
            identity: module.__hawk_resource__(:identity)
          }
      end
    end
  end

  # The ops a plan may use on one resource facade.
  @doc false
  @spec operations(module()) :: [map()]
  def operations(module) do
    case normalize_resource(module) do
      nil -> []
      resource -> resource_ops(resource).ops
    end
  end

  defp resource_ops(resource) do
    routes = resource.resource |> Hawk.JsonApi.Routes.routes() |> MapSet.new(& &1.action)

    ops =
      if(:index in routes or :show in routes, do: [read_op(resource)], else: []) ++
        if(:create in routes, do: [create_op(resource)], else: []) ++
        if(:update in routes, do: [update_op(resource)], else: []) ++
        if(:delete in routes, do: [delete_op()], else: []) ++
        if(:action in routes, do: action_ops(resource), else: [])

    %{
      type: resource.json_api.type,
      resource: resource.resource,
      ops: ops
    }
  end

  defp read_op(resource) do
    reader = resource.reader

    {filters, sorts} =
      if reader && Code.ensure_loaded?(reader) do
        {
          public_filter_keys(reader),
          reader_values(reader, :sort_keys)
        }
      else
        {[], []}
      end

    # The identity is always available as a filter and sort, even if the reader
    # doesn't declare it explicitly (it's the member-lookup key).
    filters = ensure_identity(filters, resource.identity)
    sorts = ensure_identity(sorts, resource.identity)

    %{op: :read, filters: Enum.sort(filters), sorts: Enum.sort(sorts)}
  end

  defp ensure_identity(keys, identity) do
    if identity in keys, do: keys, else: keys ++ [identity]
  end

  defp create_op(resource) do
    %{op: :create}
    |> put_attrs(resource, :creatable)
    |> put_relationships(resource, :creatable)
  end

  defp update_op(resource) do
    %{op: :update}
    |> put_attrs(resource, :updatable)
    |> put_relationships(resource, :updatable)
  end

  defp delete_op, do: %{op: :delete}

  defp action_ops(resource) do
    resource.resource
    |> Actions.all_actions()
    |> Enum.map(fn {name, metadata} ->
      %{
        op: :action,
        name: name,
        doc: metadata.doc,
        params: action_params(metadata)
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  defp action_params(metadata) do
    Map.new(metadata.params, fn {name, param_meta} ->
      param = Map.take(param_meta, [:type, :doc, :example, :schema])
      {name, if(Map.has_key?(param, :type), do: Map.update!(param, :type, &param_type/1), else: param)}
    end)
  end

  defp put_attrs(op, resource, capability) do
    allowed = Map.fetch!(resource.json_api, capability)

    attrs =
      resource.json_api.attributes
      |> Map.take(allowed)
      |> Map.new(fn {name, metadata} ->
        {name, %{source: Map.get(metadata, :source, name), doc: Map.get(metadata, :doc)}}
      end)

    Map.put(op, :attrs, attrs)
  end

  defp put_relationships(op, resource, capability) do
    allowed = Map.fetch!(resource.json_api, capability)

    relationships =
      resource.json_api.relationships
      |> Map.take(allowed)
      |> Map.new(fn {name, metadata} ->
        source = Map.get(metadata, :source, name)
        target = resolve_relationship_target(resource, source)
        {name, %{source: source, doc: Map.get(metadata, :doc), target: target}}
      end)

    Map.put(op, :relationships, relationships)
  end

  defp resolve_relationship_target(resource, source) do
    model = resource.resource.__hawk_resource__(:model)

    case model.__schema__(:association, source) do
      %{related: related} -> Schema.metadata(related).type
      _no_association -> nil
    end
  end

  # Composite Ecto types such as `{:array, :string}` become nested maps so the
  # spec stays JSON-encodable: `%{array: :string}`.
  defp param_type({container, inner}) when container in [:array, :map], do: %{container => param_type(inner)}
  defp param_type(type), do: type

  defp public_filter_keys(reader) do
    if function_exported?(reader, :public_filter_keys, 0),
      do: reader_values(reader, :public_filter_keys),
      else: reader_values(reader, :filter_keys)
  end

  defp reader_values(reader, function) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, function, 0) do
      apply(reader, function, []) |> Enum.to_list()
    else
      []
    end
  end
end
