defmodule Hawk.JsonApi.Request do
  @moduledoc """
  Parses and validates JSON:API request payloads for Hawk resources.

  This is the request-side companion to `Hawk.JsonApi.Document`: it turns
  query params (`include`, `filter`, `sort`, `page`) into reader options,
  including ordered comma-separated JSON:API sort fields, rejects unknown bare
  lowercase parameter names reserved by JSON:API, validates create/update
  documents against the resource's JSON:API contract,
  and extracts writer attrs from request bodies. ID handling (full UUIDs and
  read-only short-id prefixes) also lives here. Include paths resolve external
  JSON:API relationship names to internal Reader preload keys at every path
  segment. Coordinate `near` filters preserve their nested parameter object for
  the declared Reader coordinate handler to validate and compile. Custom Reader
  filters declared with `value: :object` preserve their structured object for
  application-owned validation; nested keys remain strings and the custom
  handler receives the object as `{:eq, object}` after filter normalization.

  The external shape used for validation is resolved through
  `Hawk.JsonApi.Schema.metadata/1`.
  """

  alias Hawk.JsonApi.Schema

  @query_parameters ["fields", "filter", "include", "page", "page_number", "page_size", "sort"]

  @doc """
  Validates that an `id` is a UUID, raising otherwise.
  """
  def validate_uuid!(id, label \\ "id") do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> raise Hawk.InputError, "#{label} must be a valid UUID"
    end
  end

  @doc """
  Classifies a member `id` as a full UUID or an 8-character short-id prefix.
  """
  def member_id!(id) when is_binary(id) do
    cond do
      uuid?(id) ->
        {:uuid, id}

      short_id?(id) ->
        {:short_id, String.downcase(id)}

      true ->
        raise Hawk.InputError, "id must be a valid UUID or 8-character short id"
    end
  end

  @doc """
  Builds a UUID range filter for a short-id prefix on the given identity key.

  The prefix is padded to a lower/upper UUID bound so the normal btree UUID
  index can be used instead of `id::text LIKE 'prefix%'`. The key defaults to
  `:id` and is the resource identity for resources keyed by another field.
  """
  def short_id_filter(prefix, key \\ :id) when is_binary(prefix) and is_atom(key) do
    lower =
      IO.iodata_to_binary([
        prefix,
        "-",
        "0000",
        "-",
        "0000",
        "-",
        "0000",
        "-",
        String.duplicate("0", 12)
      ])

    upper =
      IO.iodata_to_binary([prefix, "-", "ffff", "-", "ffff", "-", "ffff", "-", String.duplicate("f", 12)])

    {:and, %{key => {:gte, lower}}, %{key => {:lte, upper}}}
  end

  @doc """
  Validates a create/update request document against the resource contract.
  """
  def validate_document!(params, model, capability, opts \\ [])
      when capability in [:creatable, :updatable] do
    data = request_data!(params)
    json_api = resource_metadata(model, opts)

    validate_type!(data, json_api.type)
    validate_update_identity!(data, capability, opts)
    validate_attribute_members!(data, json_api, capability)
    validate_relationship_members!(data, model, json_api, capability)

    :ok
  end

  @doc """
  Validates a custom-action request document.

  Hawk actions use a JSON:API top-level `meta` object, including actions with no
  declared parameters. Missing or non-object `meta` is rejected.
  """
  def validate_action_document!(params) when is_map(params) do
    case Map.get(params, "meta") do
      meta when is_map(meta) -> :ok
      _missing_or_invalid -> raise Hawk.InputError, "action request document must include a meta object"
    end
  end

  @doc """
  Extracts writer attrs from a create/update request document.
  """
  def attributes(params, model, capability, opts \\ [])
      when capability in [:creatable, :updatable] do
    json_api = resource_metadata(model, opts)
    allowed = Map.fetch!(json_api, capability)
    data = Map.get(params, "data", %{})

    data
    |> Map.get("attributes", %{})
    |> atomize_allowed(allowed, json_api)
    |> Map.merge(relationship_attrs(model, data, allowed, json_api))
  end

  @doc """
  Parses JSON:API query params into reader options.
  """
  def request_options(params, opts \\ []) when is_map(params) and is_list(opts) do
    reader = Keyword.get(opts, :reader)
    model = Keyword.get(opts, :model)
    authority = Keyword.get(opts, :authority)
    presentation = Keyword.get(opts, :presentation)

    []
    |> put_request_option(:page, parse_page(params), %{})
    |> put_request_option(
      :preloads,
      parse_include(Map.get(params, "include"), reader, model, authority, presentation),
      []
    )
    |> put_request_option(:filter, parse_filter(ordinary_filter(params), reader), :all)
    |> put_request_option(:deleted, parse_deleted_filter(params, reader), :exclude)
    |> put_sort(Map.get(params, "sort"), reader)
  end

  @doc """
  Parses JSON:API sparse fieldsets from `fields[type]=field,other_field` params.
  """
  def sparse_fieldsets(params) when is_map(params), do: parse_fields(Map.get(params, "fields"))

  @doc """
  Validates raw query parameter names before bracket notation is decoded.

  JSON:API reserves names made only from lowercase ASCII letters. Unknown names
  in that namespace raise; implementation-specific names containing a non-letter
  separator, including families such as `foo[bar]`, remain available to the host.
  """
  def validate_query_parameter_names!(query_string, extra_parameters \\ [])
      when is_binary(query_string) and is_list(extra_parameters) do
    allowed_parameters = @query_parameters ++ extra_parameters

    query_string
    |> String.split("&", trim: true)
    |> Enum.each(fn pair ->
      name = pair |> String.split("=", parts: 2) |> hd() |> URI.decode_www_form()

      if reserved_query_parameter?(name) and name not in allowed_parameters do
        raise Hawk.InputError, "unknown JSON:API query parameter #{inspect(name)}"
      end
    end)
  end

  defp reserved_query_parameter?(name), do: Regex.match?(~r/^[a-z]+$/, name)

  # Plans pick a resource by type, so they pass its own adapter as `:json_api`:
  # two resources can present the same model differently.
  defp resource_metadata(model, opts) do
    case Keyword.fetch(opts, :json_api) do
      {:ok, adapter} -> Schema.metadata(adapter)
      :error -> Schema.metadata(model, Keyword.get(opts, :presentation))
    end
  end

  defp request_data!(params) do
    case Map.get(params, "data") do
      data when is_map(data) -> data
      _other -> raise Hawk.InputError, "request document must include a data object"
    end
  end

  defp validate_type!(data, expected_type) do
    case Map.get(data, "type") do
      ^expected_type -> :ok
      _other -> raise Hawk.InputError, "expected data.type to be #{inspect(expected_type)}"
    end
  end

  defp validate_update_identity!(_data, :creatable, _opts), do: :ok

  defp validate_update_identity!(data, :updatable, opts) do
    case Map.get(data, "id") do
      nil ->
        raise Hawk.InputError, "update data.id is required"

      id ->
        body_id = validate_uuid!(id, "data.id")
        path_id = opts |> Keyword.get(:path_id, id) |> validate_uuid!("request path id")

        unless body_id == path_id do
          raise Hawk.InputError, "data.id must match the request path id"
        end
    end
  end

  defp validate_attribute_members!(data, json_api, capability) do
    attributes = Map.get(data, "attributes", %{})

    unless is_map(attributes) do
      raise Hawk.InputError, "data.attributes must be an object"
    end

    allowed = allowed_attribute_names(json_api, capability)

    attributes
    |> Map.keys()
    |> Enum.each(fn name ->
      unless MapSet.member?(allowed, name) do
        raise Hawk.InputError, "unknown attribute #{inspect(name)}"
      end
    end)
  end

  defp validate_relationship_members!(data, model, json_api, capability) do
    relationships = Map.get(data, "relationships", %{})

    unless is_map(relationships) do
      raise Hawk.InputError, "data.relationships must be an object"
    end

    allowed = allowed_relationship_names(json_api, capability)

    Enum.each(relationships, fn {name, relationship} ->
      unless MapSet.member?(allowed, name) do
        raise Hawk.InputError, "unknown relationship #{inspect(name)}"
      end

      metadata = Map.fetch!(json_api.relationships, String.to_existing_atom(name))

      if match?(%{"data" => nil}, relationship) and Map.get(metadata, :nullable, true) == false do
        raise Hawk.InputError, "relationship #{name} data must not be null"
      end

      validate_relationship_identifier!(model, Schema.relationship_source!(json_api, name), relationship)
    end)
  end

  defp allowed_attribute_names(json_api, capability) do
    json_api
    |> Map.fetch!(capability)
    |> Enum.filter(&Map.has_key?(json_api.attributes, &1))
    |> Enum.map(&to_string/1)
    |> MapSet.new()
  end

  defp allowed_relationship_names(json_api, capability) do
    json_api
    |> Map.fetch!(capability)
    |> Enum.filter(&Map.has_key?(json_api.relationships, &1))
    |> Enum.map(&to_string/1)
    |> MapSet.new()
  end

  defp validate_relationship_identifier!(model, name, %{"data" => data}) do
    association = model.__schema__(:association, name)
    expected_type = Schema.metadata(association.related).type

    case {association.cardinality, data} do
      {:one, nil} ->
        :ok

      {:one, %{"type" => ^expected_type, "id" => id}} when not is_nil(id) ->
        validate_uuid!(id, "relationship #{name} id")

      {:one, %{"type" => other_type}} ->
        raise Hawk.InputError,
              "expected relationship #{name} type to be #{inspect(expected_type)}, got #{inspect(other_type)}"

      {:many, items} when is_list(items) ->
        Enum.each(items, &validate_many_relationship_identifier!(&1, name, expected_type))

      {:many, _other} ->
        raise Hawk.InputError, "relationship #{name} data must be an array"

      {:one, _other} ->
        raise Hawk.InputError,
              "relationship #{name} data must be null or a resource identifier object"
    end
  end

  defp validate_relationship_identifier!(_model, name, _relationship) do
    raise Hawk.InputError, "relationship #{name} must include data"
  end

  defp validate_many_relationship_identifier!(
         %{"type" => expected_type, "id" => id},
         name,
         expected_type
       )
       when not is_nil(id),
       do: validate_uuid!(id, "relationship #{name} id")

  defp validate_many_relationship_identifier!(%{"type" => other_type}, name, expected_type) do
    raise Hawk.InputError,
          "expected relationship #{name} type to be #{inspect(expected_type)}, got #{inspect(other_type)}"
  end

  defp validate_many_relationship_identifier!(_item, name, _expected_type) do
    raise Hawk.InputError, "relationship #{name} data must contain resource identifier objects"
  end

  defp atomize_allowed(attrs, allowed, json_api) do
    allowed_by_name = Map.new(allowed, &{to_string(&1), &1})

    attrs
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      case Map.fetch(allowed_by_name, key) do
        {:ok, field} -> Map.put(acc, writable_attribute_key(json_api, field), value)
        :error -> acc
      end
    end)
  end

  defp writable_attribute_key(json_api, field) do
    json_api.attributes
    |> Map.fetch!(field)
    |> Map.get(:source, field)
  end

  defp relationship_attrs(model, data, allowed, json_api) do
    allowed_by_name = Map.new(allowed, &{to_string(&1), &1})

    data
    |> Map.get("relationships", %{})
    |> Enum.reduce(%{}, fn {name, %{"data" => relationship}}, attrs ->
      case Map.fetch(allowed_by_name, name) do
        {:ok, key} ->
          source = Schema.relationship_source!(json_api, key)
          association = writable_relationship_association!(model, source)
          Map.put(attrs, association.owner_key, relationship_id(relationship))

        :error ->
          attrs
      end
    end)
  end

  defp writable_relationship_association!(model, source) do
    association = model.__schema__(:association, source)

    case association do
      %Ecto.Association.BelongsTo{} ->
        association

      _other ->
        raise ArgumentError,
              "relationship #{source} is not writable; only belongs_to relationships can be mapped to writer attrs"
    end
  end

  defp relationship_id(%{"id" => id}), do: id
  defp relationship_id(nil), do: nil

  defp put_request_option(opts, _key, value, value), do: opts
  defp put_request_option(opts, key, value, _empty), do: Keyword.put(opts, key, value)

  defp put_sort(opts, nil, _reader), do: opts
  defp put_sort(opts, "", _reader), do: opts

  defp put_sort(opts, sort, reader) when is_binary(sort) do
    order =
      sort
      |> String.split(",")
      |> Enum.map(&parse_sort_field!(&1, reader))

    Keyword.put(opts, :sort, order)
  end

  defp put_sort(_opts, _sort, _reader), do: raise(Hawk.InputError, "sort must be a string")

  defp parse_sort_field!("", _reader), do: raise(Hawk.InputError, "sort fields must not be empty")

  defp parse_sort_field!("-" <> column, reader),
    do: {:desc, declared_reader_key!(reader, :sort_keys, column, "sort column")}

  defp parse_sort_field!(column, reader), do: {:asc, declared_reader_key!(reader, :sort_keys, column, "sort column")}

  defp parse_page(params) do
    case Map.get(params, "page", %{}) do
      page when is_map(page) ->
        %{}
        |> put_page_value(:size, Map.get(page, "size") || Map.get(params, "page_size"))
        |> put_page_value(:number, Map.get(page, "number") || Map.get(params, "page_number"))
        |> put_page_after(Map.get(page, "after"))
        |> put_page_total(Map.get(page, "total"))

      _page ->
        raise Hawk.InputError, "page must be an object"
    end
  end

  defp put_page_value(page, _key, nil), do: page
  defp put_page_value(page, key, value) when is_integer(value), do: Map.put(page, key, value)

  defp put_page_value(page, key, value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> Map.put(page, key, integer)
      _invalid -> invalid_page_value!(key)
    end
  end

  defp put_page_value(_page, key, _value), do: invalid_page_value!(key)

  defp invalid_page_value!(key), do: raise(Hawk.InputError, "page[#{key}] must be an integer")

  defp put_page_after(page, nil), do: page
  defp put_page_after(page, value) when is_binary(value), do: Map.put(page, :after, value)
  defp put_page_after(_page, _value), do: raise(Hawk.InputError, "page[after] must be a string")

  defp put_page_total(page, nil), do: page
  defp put_page_total(page, true), do: Map.put(page, :total, true)
  defp put_page_total(page, "true"), do: Map.put(page, :total, true)
  defp put_page_total(page, "1"), do: Map.put(page, :total, true)
  defp put_page_total(page, false), do: Map.put(page, :total, false)
  defp put_page_total(page, "false"), do: Map.put(page, :total, false)
  defp put_page_total(page, "0"), do: Map.put(page, :total, false)

  defp put_page_total(_page, _value),
    do: raise(Hawk.InputError, "page[total] must be a boolean")

  defp parse_fields(nil), do: %{}
  defp parse_fields(fields) when fields == %{}, do: %{}

  defp parse_fields(fields) when is_map(fields) do
    Map.new(fields, fn {type, fieldset} ->
      {field_type!(type), parse_fieldset!(fieldset)}
    end)
  end

  defp parse_fields(_fields), do: raise(Hawk.InputError, "fields must be an object")

  defp field_type!(type) when is_binary(type), do: type
  defp field_type!(type) when is_atom(type), do: Atom.to_string(type)
  defp field_type!(_type), do: raise(Hawk.InputError, "field resource type must be a string")

  defp parse_fieldset!(fieldset) when is_binary(fieldset) do
    fieldset
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> MapSet.new()
  end

  defp parse_fieldset!(_fieldset), do: raise(Hawk.InputError, "field set must be a string")

  defp parse_filter(nil, _reader), do: :all
  defp parse_filter(filter, _reader) when filter == %{}, do: :all

  defp parse_filter(filter, reader) when is_map(filter) do
    Map.new(filter, fn {raw_key, raw_value} ->
      key = parse_filter_key!(raw_key, reader)
      value_type = declared_filter_value_type(reader, key)
      value = parse_filter_value!(raw_value, value_type, key)
      validate_declared_near!(key, value, reader)
      {key, value}
    end)
  end

  defp parse_filter(_filter, _reader), do: raise(Hawk.InputError, "filter must be an object")

  defp ordinary_filter(params) do
    case Map.get(params, "filter") do
      filter when is_map(filter) -> filter |> Map.delete("deleted") |> Map.delete(:deleted)
      filter -> filter
    end
  end

  defp parse_deleted_filter(params, reader) do
    filter = Map.get(params, "filter")

    value =
      if is_map(filter) do
        Map.get(filter, "deleted", Map.get(filter, :deleted))
      end

    case {value, reader_soft_delete(reader)} do
      {nil, _soft_delete} ->
        :exclude

      {_value, nil} ->
        raise Hawk.InputError, "unknown filter key \"deleted\""

      {value, %{expose: expose}} ->
        mode = parse_deleted_mode!(value)

        if mode in expose do
          mode
        else
          raise Hawk.InputError, "deleted filter #{inspect(value)} is not exposed by this reader"
        end
    end
  end

  defp parse_deleted_mode!("include"), do: :include
  defp parse_deleted_mode!("only"), do: :only
  defp parse_deleted_mode!(:include), do: :include
  defp parse_deleted_mode!(:only), do: :only

  defp parse_deleted_mode!(value) do
    raise Hawk.InputError, "invalid deleted filter #{inspect(value)}; expected \"include\" or \"only\""
  end

  defp reader_soft_delete(nil), do: nil

  defp reader_soft_delete(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :soft_delete, 0),
      do: reader.soft_delete(),
      else: nil
  end

  defp validate_declared_near!(_key, _value, nil), do: :ok

  defp validate_declared_near!(key, {:near, _params}, reader) do
    coordinate_filters =
      if Code.ensure_loaded?(reader) and function_exported?(reader, :coordinate_filters, 0) do
        reader.coordinate_filters()
      else
        %{}
      end

    unless Map.has_key?(coordinate_filters, key) do
      raise Hawk.InputError,
            "filter operator near requires a declared coordinate filter for #{inspect(key)}"
    end
  end

  defp validate_declared_near!(_key, _value, _reader), do: :ok

  defp parse_filter_key!(key, nil) when is_atom(key), do: key

  defp parse_filter_key!(key, reader) when is_atom(key) do
    declared_reader_key!(reader, public_filter_keys_function(reader), Atom.to_string(key), "filter key")
  end

  defp parse_filter_key!(key, reader) when is_binary(key) do
    declared_reader_key!(reader, public_filter_keys_function(reader), key, "filter key")
  end

  # Internal filters (`filter :key, internal: true`) stay usable by policy
  # scopes and server code, but are unknown to HTTP clients.
  defp public_filter_keys_function(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :public_filter_keys, 0),
      do: :public_filter_keys,
      else: :filter_keys
  end

  defp declared_filter_value_type(nil, _key), do: nil

  defp declared_filter_value_type(reader, key) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :filter_value_types, 0) do
      Map.get(reader.filter_value_types(), key)
    end
  end

  defp parse_filter_value!(value, :object, _key) when is_map(value),
    do: preserve_object_value(value)

  defp parse_filter_value!(_value, :object, key),
    do: raise(Hawk.InputError, "filter #{inspect(key)} requires an object value")

  defp parse_filter_value!(%{} = value, nil, _key) when map_size(value) == 1 do
    [{operator, operand}] = Map.to_list(value)
    operator = parse_filter_operator!(operator)
    {operator, parse_filter_operand!(operator, operand)}
  end

  defp parse_filter_value!(value, nil, _key) when is_list(value) or is_map(value),
    do: raise(Hawk.InputError, "filter value must be a scalar")

  defp parse_filter_value!(value, nil, _key), do: parse_filter_scalar(value)

  defp preserve_object_value(value) when is_map(value) do
    Map.new(value, fn {key, nested_value} ->
      {key, preserve_object_value(nested_value)}
    end)
  end

  defp preserve_object_value(value) when is_list(value),
    do: Enum.map(value, &preserve_object_value/1)

  defp preserve_object_value(value), do: parse_filter_scalar(value)

  defp parse_filter_operand!(:near, operand) when is_map(operand), do: operand

  defp parse_filter_operand!(:near, _operand),
    do: raise(Hawk.InputError, "filter operator near requires an object")

  defp parse_filter_operand!(operator, values) when operator in [:in, :not_in] and is_list(values),
    do: Enum.map(values, &parse_filter_scalar!/1)

  defp parse_filter_operand!(operator, _operand) when operator in [:in, :not_in],
    do: raise(Hawk.InputError, "filter operator #{operator} requires a list")

  defp parse_filter_operand!(_operator, operand) when is_list(operand) or is_map(operand),
    do: raise(Hawk.InputError, "filter operator requires a scalar operand")

  # Text to search for, even when it reads "true".
  defp parse_filter_operand!(operator, operand) when operator in [:like, :ilike], do: operand

  defp parse_filter_operand!(_operator, operand), do: parse_filter_scalar(operand)

  defp parse_filter_scalar!(value) when is_list(value) or is_map(value),
    do: raise(Hawk.InputError, "filter list values must be scalars")

  defp parse_filter_scalar!(value), do: parse_filter_scalar(value)

  defp parse_filter_operator!(operator) when is_atom(operator), do: operator

  defp parse_filter_operator!(operator)
       when operator in ["eq", "neq", "in", "not_in", "lt", "lte", "gt", "gte", "like", "ilike", "near"] do
    String.to_existing_atom(operator)
  end

  defp parse_filter_operator!(operator),
    do: raise(Hawk.InputError, "unsupported filter operator #{inspect(operator)}")

  defp parse_filter_scalar("true"), do: true
  defp parse_filter_scalar("false"), do: false
  defp parse_filter_scalar(value), do: value

  defp parse_include(nil, _reader, _model, _authority, _presentation), do: []
  defp parse_include("", _reader, _model, _authority, _presentation), do: []

  defp parse_include(include, reader, model, authority, presentation) when is_binary(include) do
    include
    |> String.split(",")
    |> Enum.map(&include_segments!/1)
    |> Enum.map(&include_path_to_preload(&1, reader, model, authority, presentation))
    |> Enum.reduce([], &merge_preload/2)
    |> Enum.reverse()
  end

  defp parse_include(_include, _reader, _model, _authority, _presentation),
    do: raise(Hawk.InputError, "include must be a string")

  defp include_segments!(path) do
    segments = String.split(path, ".")

    if "" in segments do
      raise Hawk.InputError, "include paths must not contain empty segments"
    end

    segments
  end

  defp include_path_to_preload([segment], reader, model, authority, presentation) do
    include_atom!(segment, reader, model, authority, presentation)
  end

  defp include_path_to_preload([segment | rest], reader, model, authority, presentation) do
    key = include_atom!(segment, reader, model, authority, presentation)
    nested_reader = preload_reader(reader, model, key)
    nested_model = preload_model(model, key)

    {key, [include_path_to_preload(rest, nested_reader, nested_model, authority, presentation)]}
  end

  defp include_atom!(segment, reader, nil, _authority, _presentation), do: internal_include_atom!(segment, reader)

  defp include_atom!(segment, reader, model, authority, presentation) do
    json_api = Schema.metadata(model, presentation)

    with {:ok, {name, source}} <- Schema.relationship_mapping(json_api, segment),
         true <- Schema.visible_field?(json_api, name, authority),
         true <- source in preload_keys(reader) do
      source
    else
      _unknown_or_unavailable -> raise Hawk.InputError, "unknown include #{inspect(segment)}"
    end
  end

  defp internal_include_atom!(segment, nil), do: existing_param_atom!(segment, "include")

  defp internal_include_atom!(segment, reader) do
    reader
    |> preload_keys()
    |> Enum.find(&(to_string(&1) == segment))
    |> case do
      nil -> raise Hawk.InputError, "unknown include #{inspect(segment)}"
      key -> key
    end
  end

  defp declared_reader_key!(nil, _function, value, label), do: existing_param_atom!(value, label)

  defp declared_reader_key!(reader, function, value, label) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, function, 0) do
      reader
      |> apply(function, [])
      |> Enum.find(&(to_string(&1) == value))
      |> case do
        nil -> raise Hawk.InputError, "unknown #{label} #{inspect(value)}"
        key -> key
      end
    else
      existing_param_atom!(value, label)
    end
  end

  defp preload_keys(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :preload_keys, 0) do
      reader.preload_keys()
    else
      MapSet.new()
    end
  end

  defp preload_reader(reader, model, key) do
    declared_reader =
      if Code.ensure_loaded?(reader) and function_exported?(reader, :preload_readers, 0) do
        Map.get(reader.preload_readers(), key)
      end

    declared_reader || association_reader(model, key)
  end

  defp association_reader(nil, _key), do: nil

  defp association_reader(model, key) do
    if function_exported?(model, :__hawk_association_reader__, 1) do
      case model.__hawk_association_reader__(key) do
        {:ok, reader} -> reader
        _missing -> nil
      end
    end
  end

  defp preload_model(nil, _key), do: nil

  defp preload_model(model, key) do
    case model.__schema__(:association, key) do
      nil -> nil
      association -> association.related
    end
  end

  defp merge_preload(preload, acc) when is_atom(preload) do
    if Enum.any?(acc, &preload_key?(&1, preload)), do: acc, else: [preload | acc]
  end

  defp merge_preload({key, nested}, acc) do
    case Enum.split_with(acc, &preload_key?(&1, key)) do
      {[], rest} ->
        [{key, nested} | rest]

      {[existing], rest} ->
        [{key, merge_nested_preloads(existing, nested)} | rest]
    end
  end

  defp preload_key?({key, _nested}, key), do: true
  defp preload_key?(key, key), do: true
  defp preload_key?(_preload, _key), do: false

  defp merge_nested_preloads({_key, existing}, nested),
    do: nested |> Enum.reduce(existing, &merge_preload/2) |> Enum.reverse()

  defp merge_nested_preloads(_key, nested), do: nested

  defp existing_param_atom!(value, label) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError ->
      reraise Hawk.InputError, [message: "unknown #{label} #{inspect(value)}"], __STACKTRACE__
  end

  defp uuid?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))
  defp short_id?(id), do: Regex.match?(~r/\A[0-9a-fA-F]{8}\z/, id)
end
