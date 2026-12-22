defmodule Hawk.ResourceContract do
  @moduledoc """
  Validates that a Hawk resource's declarations agree with its Ecto model.
  """

  @doc """
  Validates that a Hawk resource's declarations agree with its Ecto model and
  reader/policy siblings: JSON:API attributes/relationships, reader preloads/
  sorts/filters, and scoped policy filters. Raises on drift; returns `:ok`.

  ## Options

    * `:require_relationship_preloads` — when true, every exposed relationship
      must be preloadable by the reader.
  """
  def validate!(resource, model, opts \\ []) when is_atom(resource) and is_atom(model) do
    json_api = resolve_json_api(resource, model, opts)
    reader = resource_module(resource, :reader, Reader)
    policy = resource_module(resource, :policy, Policy)

    if json_api do
      json_api = do_validate_model!(model, json_api)
      validate_reader_preloads!(reader, json_api)
      maybe_validate_relationship_preloads!(reader, json_api, opts)
    end

    validate_reader_sorts!(reader, model)
    validate_reader_filters!(reader, model)
    validate_reader_coordinate_filters!(reader, model)
    validate_policy_filters!(policy, reader)
    validate_write_scopes!(policy)
    validate_reader_source!(reader, policy, model)

    :ok
  end

  @doc """
  Validates a model's resolved JSON:API adapter against its schema, without
  requiring reader or policy modules.

  Useful for standalone models whose adapter is the only declared contract
  surface (e.g. computed-attribute resources).
  """
  def validate_model!(model, opts \\ []) when is_atom(model) and is_list(opts) do
    json_api =
      case Keyword.fetch(opts, :json_api) do
        {:ok, adapter} -> adapter_metadata(adapter)
        :error -> Hawk.JsonApi.Schema.metadata(model)
      end

    do_validate_model!(model, json_api)
  end

  defp resolve_json_api(resource, model, opts) do
    cond do
      adapter = Keyword.get(opts, :json_api) ->
        adapter_metadata(adapter)

      function_exported?(resource, :__hawk_resource__, 1) ->
        case resource.__hawk_resource__(:json_api) do
          false -> false
          adapter -> adapter_metadata(adapter)
        end

      true ->
        Hawk.JsonApi.Schema.metadata(model)
    end
  end

  defp adapter_metadata(adapter) when is_atom(adapter) do
    Code.ensure_compiled(adapter)

    if function_exported?(adapter, :__hawk_json_api__, 0) do
      adapter.__hawk_json_api__() |> normalize_metadata()
    else
      raise ArgumentError,
            "Hawk resource json_api adapter #{inspect(adapter)} must define __hawk_json_api__/0"
    end
  end

  defp normalize_metadata(metadata) do
    Map.merge(%{attributes: %{}, relationships: %{}, creatable: [], updatable: []}, metadata)
  end

  defp do_validate_model!(model, json_api) when is_atom(model) do
    validate_json_api_attributes!(model, json_api)
    validate_json_api_relationships!(model, json_api)
    validate_write_fields!(json_api)
    validate_writable_relationships!(model, json_api)

    json_api
  end

  defp validate_json_api_attributes!(model, json_api) do
    schema_fields = model.__schema__(:fields) |> MapSet.new()

    json_api.attributes
    |> Enum.reject(fn {name, metadata} ->
      MapSet.member?(schema_fields, name) or computed_attribute?(metadata, schema_fields)
    end)
    |> Enum.map(fn {name, _metadata} -> name end)
    |> raise_if_any!("JSON:API attributes must be schema fields")
  end

  defp computed_attribute?(%{resolver: resolver}, _schema_fields) when is_function(resolver, 1),
    do: true

  defp computed_attribute?(%{resolver: resolver}, _schema_fields) when is_function(resolver, 2),
    do: true

  defp computed_attribute?(%{source: source}, schema_fields) when is_atom(source),
    do: MapSet.member?(schema_fields, source)

  defp computed_attribute?(_metadata, _schema_fields), do: false

  defp validate_json_api_relationships!(model, json_api) do
    associations = model.__schema__(:associations) |> MapSet.new()

    json_api.relationships
    |> Enum.reject(fn {name, metadata} ->
      source = Map.get(metadata, :source, name)
      MapSet.member?(associations, source)
    end)
    |> Enum.map(fn {name, _metadata} -> name end)
    |> raise_if_any!("JSON:API relationships must be schema associations")
  end

  defp validate_write_fields!(json_api) do
    exposed =
      json_api.attributes
      |> Map.keys()
      |> Kernel.++(Map.keys(json_api.relationships))
      |> MapSet.new()

    writable =
      [:creatable, :updatable]
      |> Enum.flat_map(&Map.fetch!(json_api, &1))
      |> Enum.uniq()

    writable
    |> Enum.reject(&MapSet.member?(exposed, &1))
    |> raise_if_any!("JSON:API writable fields must be declared attributes or relationships")
  end

  defp validate_writable_relationships!(model, json_api) do
    writable =
      [:creatable, :updatable]
      |> Enum.flat_map(&Map.fetch!(json_api, &1))
      |> Enum.uniq()
      |> MapSet.new()

    json_api.relationships
    |> Enum.reject(fn {name, metadata} ->
      source = Map.get(metadata, :source, name)

      not MapSet.member?(writable, name) or
        match?(%Ecto.Association.BelongsTo{}, model.__schema__(:association, source))
    end)
    |> Enum.map(fn {name, _metadata} -> name end)
    |> raise_if_any!("JSON:API writable relationships must be belongs_to associations")
  end

  defp validate_reader_preloads!(reader, json_api) do
    relationship_sources = relationship_sources(json_api)

    reader
    |> reader_values(:preload_keys)
    |> Enum.reject(&MapSet.member?(relationship_sources, &1))
    |> raise_if_any!("reader preloads must be declared JSON:API relationships")
  end

  defp maybe_validate_relationship_preloads!(reader, json_api, opts) do
    if Keyword.get(opts, :require_relationship_preloads, false) do
      preloads = reader |> reader_values(:preload_keys) |> MapSet.new()

      json_api.relationships
      |> Enum.map(fn {name, metadata} -> Map.get(metadata, :source, name) end)
      |> Enum.reject(&MapSet.member?(preloads, &1))
      |> raise_if_any!("JSON:API relationships must be declared reader preloads")
    end
  end

  defp relationship_sources(json_api) do
    MapSet.new(json_api.relationships, fn {name, metadata} ->
      Map.get(metadata, :source, name)
    end)
  end

  defp validate_reader_sorts!(reader, model) do
    schema_fields = model.__schema__(:fields) |> MapSet.new()

    reader
    |> reader_values(:sort_keys)
    |> Enum.reject(&MapSet.member?(schema_fields, &1))
    |> raise_if_any!("reader sorts must be schema fields")
  end

  defp validate_reader_filters!(reader, model) do
    schema_fields = model.__schema__(:fields) |> MapSet.new()
    handlers = reader_filter_handler_keys(reader)

    reader
    |> reader_values(:filter_keys)
    |> Enum.reject(&(MapSet.member?(schema_fields, &1) or MapSet.member?(handlers, &1)))
    |> raise_if_any!("reader filters must be schema fields or custom filter handlers")
  end

  defp validate_reader_coordinate_filters!(reader, model) do
    coordinate_filters = reader_values(reader, :coordinate_filters)

    invalid_keys =
      case coordinate_filters do
        filters when is_map(filters) ->
          filters
          |> Map.keys()
          |> Enum.reject(&(model.__schema__(:type, &1) == Geo.PostGIS.Geometry))

        _missing ->
          []
      end

    raise_if_any!(
      invalid_keys,
      "reader coordinate filters must be Geo.PostGIS.Geometry schema fields"
    )
  end

  defp validate_policy_filters!(policy, reader) do
    declared_reader_filters =
      reader
      |> reader_values(:filter_keys)
      |> MapSet.new()
      |> MapSet.union(reader_filter_handler_keys(reader))

    for {key, label} <- [read: "read", write_roles: "write"] do
      policy
      |> policy_filters(key)
      |> Enum.reject(&MapSet.member?(declared_reader_filters, &1))
      |> raise_if_any!("policy #{label} filters must be declared reader filters")
    end
  end

  # A role that reads only some rows but writes any row is almost always a
  # missing scope. `role(name, :all)` in a write block states that it is not.
  defp validate_write_scopes!(policy) do
    metadata = policy_metadata(policy)
    scoped_readers = for {role, {:scoped, _scopes, _filter}} <- metadata.read, do: role

    unscoped = for {role, :unscoped} <- metadata.write_roles, role in scoped_readers, do: role

    raise_if_any!(
      unscoped,
      "write(roles: ...) lets roles with scoped reads write any row; declare their scopes in a " <>
        "`write do ... end` block, or `role(name, :all)` if that is intended"
    )
  end

  defp validate_reader_source!(reader, policy, model) do
    source_query = reader_values(reader, :source_query)

    if is_function(source_query, 1) do
      unless Code.ensure_loaded?(policy) and function_exported?(policy, :__hawk_policy__, 0) and
               policy.__hawk_policy__().write == :never do
        raise ArgumentError,
              "source-backed reader #{inspect(reader)} requires an explicit write(:never) policy"
      end

      declared_fields = MapSet.new(model.__schema__(:fields))
      handler_keys = reader_filter_handler_keys(reader)

      preload_owner_keys = reader_preload_owner_keys(reader, model)

      required_fields =
        [Hawk.JsonApi.Schema.identity(model)] ++
          Enum.reject(reader_values(reader, :filter_keys), &MapSet.member?(handler_keys, &1)) ++
          Enum.to_list(reader_values(reader, :sort_keys)) ++
          preload_owner_keys ++
          case reader_values(reader, :soft_delete) do
            %{field: field} -> [field]
            _ -> []
          end

      required_fields
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(declared_fields, &1))
      |> raise_if_any!("source-backed reader fields must be declared schema fields")
    end
  end

  defp reader_preload_owner_keys(reader, model) do
    reader
    |> reader_values(:preload_keys)
    |> Enum.flat_map(fn key ->
      case model.__schema__(:association, key) do
        %{owner_key: owner_key} -> [owner_key]
        _ -> []
      end
    end)
  end

  defp reader_filter_handler_keys(reader) do
    case reader_values(reader, :filter_handlers) do
      handlers when is_map(handlers) -> handlers |> Map.keys() |> MapSet.new()
      _other -> MapSet.new()
    end
  end

  defp policy_filters(policy, key) do
    policy
    |> policy_metadata()
    |> Map.fetch!(key)
    |> Enum.flat_map(&policy_role_filter_keys/1)
    |> Enum.uniq()
  end

  defp policy_metadata(policy) do
    if Code.ensure_loaded?(policy) and function_exported?(policy, :__hawk_policy__, 0),
      do: Map.merge(%{read: [], write_roles: []}, policy.__hawk_policy__()),
      else: %{read: [], write_roles: []}
  end

  defp policy_role_filter_keys({_role, {:scoped, scopes, filter}}) do
    Enum.map(scopes, &policy_scope_filter_key/1) ++ Map.keys(filter)
  end

  defp policy_role_filter_keys({_role, _unscoped_or_owned}), do: []

  defp policy_scope_filter_key({filter_key, _scope_key}), do: filter_key
  defp policy_scope_filter_key(scope_key) when is_atom(scope_key), do: scope_key

  defp resource_module(resource, key, suffix) do
    if Code.ensure_loaded?(resource) and function_exported?(resource, :__hawk_resource__, 1) do
      case resource.__hawk_resource__(key) do
        false -> Module.concat(resource, suffix)
        module -> module
      end
    else
      Module.concat(resource, suffix)
    end
  end

  defp reader_values(reader, function) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, function, 0) do
      apply(reader, function, [])
    else
      []
    end
  end

  defp raise_if_any!([], _message), do: :ok

  defp raise_if_any!(values, message) do
    inspected = values |> Enum.sort() |> Enum.map_join(", ", &inspect/1)
    raise ArgumentError, "#{message}: #{inspected}"
  end
end
