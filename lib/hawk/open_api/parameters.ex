defmodule Hawk.OpenApi.Parameters do
  @moduledoc false

  # Describes HTTP query/path parameters from normalized resource metadata.
  # Operation assembly and reusable-component extraction stay with OpenApi.

  def index_parameters(resource) do
    [
      include_parameter(resource),
      sort_parameter(resource),
      page_size_parameter(resource.reader),
      %{name: "page[number]", in: "query", schema: %{type: "integer", minimum: 1}},
      %{
        name: "page[after]",
        in: "query",
        schema: %{type: "string"},
        description: "Opaque forward cursor. Cannot be combined with page[number]."
      },
      %{
        name: "page[total]",
        in: "query",
        schema: %{type: "boolean"},
        description: "Set to true to include meta.page.total_count for the authorized, unpaginated collection."
      },
      filter_parameter(resource),
      fields_parameter(resource)
    ]
  end

  defp page_size_parameter(reader) do
    Code.ensure_loaded(reader)
    default = if function_exported?(reader, :default_page_size, 0), do: reader.default_page_size(), else: 100
    maximum = if function_exported?(reader, :max_page_size, 0), do: reader.max_page_size(), else: 100

    %{
      name: "page[size]",
      in: "query",
      schema:
        %{type: "integer", minimum: 1, default: default, maximum: maximum}
        |> Map.reject(fn {_key, value} -> is_nil(value) end)
    }
  end

  # Sparse fieldsets: `fields[type]=a,b` selects which attributes to return
  # per resource type. There is one `fields` object whose keys are resource
  # types and whose values are comma-separated field lists. The keys are not
  # enumerable here (they include related types discovered through includes),
  # so the schema is intentionally free-form rather than a fixed enum.
  def fields_parameter(_resource) do
    # JSON:API sparse fieldsets use bracket-notation query params
    # (`fields[type]=a,b`), which Phoenix decodes into a nested map. OpenAPI has
    # no clean serialization style for that, so this is a free-form object
    # with a prose description rather than a `style` hint that would mislead
    # code generators.
    %{
      name: "fields",
      in: "query",
      description:
        "JSON:API sparse fieldsets (`fields[type]=a,b`). One key per resource type, value a comma-separated list of attributes/relationships to return.",
      schema: %{type: "object", additionalProperties: %{type: "string"}}
    }
  end

  # JSON:API filter serialization is not standardized, so this is a free-form
  # object rather than a rigid per-key schema: the parser accepts any subset of
  # the reader's declared filter keys, and custom `filter/2` handlers may build
  # arbitrary Ecto fragments from the parsed value. The description names the
  # declared keys and calls out typed integer and coordinate contracts without
  # pretending generic custom handlers have schema-derived semantics. Declared
  # coordinate and explicitly object-valued fields get concrete outer schemas;
  # other fields remain open.
  defp filter_parameter(resource) do
    keys = filter_key_names(resource)
    ops = Enum.join(filter_operators(resource), ", ")
    keys_desc = if keys == [], do: "none", else: Enum.join(keys, ", ")
    integer_desc = integer_filter_description(resource)
    coordinate_desc = coordinate_filter_description(resource)
    object_desc = object_filter_description(resource)

    %{
      name: "filter",
      in: "query",
      description:
        "JSON:API-style filters over declared reader columns (`filter[key]=value` or " <>
          "`filter[key][op]=value`). Keys: #{keys_desc}. For ordinary filters, a bare " <>
          "value is equality and a nested object contains exactly one operator. " <>
          "Available operator names: #{ops}." <>
          integer_desc <> coordinate_desc <> object_desc,
      schema: filter_schema(resource)
    }
  end

  defp filter_key_names(resource) do
    (filter_keys(resource.reader) ++ soft_delete_filter_keys(resource.reader))
    |> Enum.sort()
    |> Enum.map(&to_string/1)
  end

  defp soft_delete_filter_keys(reader) do
    case reader_soft_delete(reader) do
      %{expose: expose} when expose != [] -> [:deleted]
      _other -> []
    end
  end

  defp filter_keys(reader) do
    cond do
      not Code.ensure_loaded?(reader) -> []
      function_exported?(reader, :public_filter_keys, 0) -> reader.public_filter_keys() |> Enum.to_list()
      function_exported?(reader, :filter_keys, 0) -> reader.filter_keys() |> Enum.to_list()
      true -> []
    end
  end

  defp filter_operators(resource) do
    operators = ["eq", "neq", "in", "not_in", "lt", "lte", "gt", "gte", "like", "ilike"]

    if map_size(reader_coordinate_filters(resource.reader)) > 0 do
      operators ++ ["near"]
    else
      operators
    end
  end

  defp filter_schema(resource) do
    coordinate_properties =
      Map.new(reader_coordinate_filters(resource.reader), fn {key, metadata} ->
        {key,
         %{
           type: "object",
           additionalProperties: false,
           required: [:near],
           properties: %{
             near: %{
               type: "object",
               additionalProperties: false,
               required: [:lat, :lng, :radius_meters],
               properties: %{
                 lat: %{type: "number", format: "double", minimum: -90, maximum: 90},
                 lng: %{type: "number", format: "double", minimum: -180, maximum: 180},
                 radius_meters: %{
                   type: "number",
                   format: "double",
                   exclusiveMinimum: 0,
                   maximum: metadata.max_radius_meters
                 }
               }
             }
           }
         }}
      end)

    object_properties =
      Map.new(reader_filter_value_types(resource.reader), fn {key, :object} ->
        {key, %{type: "object", additionalProperties: true}}
      end)

    properties =
      coordinate_properties
      |> Map.merge(object_properties)
      |> Map.merge(soft_delete_filter_properties(resource.reader))

    %{type: "object", additionalProperties: true}
    |> maybe_put_filter_properties(properties)
  end

  defp maybe_put_filter_properties(schema, properties) when properties == %{}, do: schema
  defp maybe_put_filter_properties(schema, properties), do: Map.put(schema, :properties, properties)

  defp soft_delete_filter_properties(reader) do
    case reader_soft_delete(reader) do
      %{expose: expose} when expose != [] ->
        %{deleted: %{type: "string", enum: Enum.map(expose, &to_string/1)}}

      _other ->
        %{}
    end
  end

  defp reader_soft_delete(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :soft_delete, 0),
      do: reader.soft_delete(),
      else: nil
  end

  defp object_filter_description(resource) do
    keys =
      resource.reader
      |> reader_filter_value_types()
      |> Enum.filter(fn {_key, value_type} -> value_type == :object end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    case keys do
      [] ->
        ""

      keys ->
        names = Enum.map_join(keys, ", ", &to_string/1)

        " Object-valued custom filters (#{names}) accept a structured object " <>
          "that is passed to the custom handler for member-level validation."
    end
  end

  defp coordinate_filter_description(resource) do
    coordinate_filters = reader_coordinate_filters(resource.reader)

    case Enum.sort(coordinate_filters) do
      [] ->
        ""

      filters ->
        keys = Enum.map_join(filters, ", ", fn {key, _metadata} -> to_string(key) end)

        maximum_description = coordinate_maximum_description(filters)

        " Coordinate fields (#{keys}): near requires lat, lng, and radius_meters; " <>
          maximum_description <> "."
    end
  end

  defp coordinate_maximum_description([{_key, metadata}]) do
    "maximum radius: #{metadata.max_radius_meters} meters"
  end

  defp coordinate_maximum_description(filters) do
    maxima =
      Enum.map_join(filters, ", ", fn {key, metadata} ->
        "#{key}=#{metadata.max_radius_meters} meters"
      end)

    "maximum radii: #{maxima}"
  end

  defp reader_coordinate_filters(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :coordinate_filters, 0) do
      Map.drop(reader.coordinate_filters(), internal_filter_keys(reader))
    else
      %{}
    end
  end

  defp reader_filter_value_types(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :filter_value_types, 0) do
      Map.drop(reader.filter_value_types(), internal_filter_keys(reader))
    else
      %{}
    end
  end

  defp internal_filter_keys(reader) do
    if function_exported?(reader, :internal_filter_keys, 0),
      do: Enum.to_list(reader.internal_filter_keys()),
      else: []
  end

  defp integer_filter_description(resource) do
    integer_keys = integer_filter_key_names(resource)

    case integer_keys do
      [] ->
        ""

      keys ->
        operators =
          Hawk.Reader.FilterCompiler.integer_operators()
          |> Enum.map_join(", ", &to_string/1)

        " Integer fields (#{Enum.join(keys, ", ")}) accept: #{operators}. " <>
          "Their operands are cast to integers; invalid values are rejected."
    end
  end

  defp integer_filter_key_names(resource) do
    custom_keys =
      if Code.ensure_loaded?(resource.reader) and function_exported?(resource.reader, :filter_handlers, 0) do
        resource.reader.filter_handlers() |> Map.keys() |> MapSet.new()
      else
        MapSet.new()
      end

    resource.reader
    |> filter_keys()
    |> Enum.reject(&MapSet.member?(custom_keys, &1))
    |> Enum.filter(&(resource.model.__schema__(:type, &1) == :integer))
    |> Enum.sort()
    |> Enum.map(&to_string/1)
  end

  def include_parameter(_resource) do
    %{
      name: "include",
      in: "query",
      description:
        "Comma-separated relationship paths. Use dots for nested paths. " <>
          "Each segment uses the selected " <>
          "presentation's relationship names and must be allowed by the reader and policy. " <>
          "An empty value includes no related resources; supported paths have no fixed depth limit.",
      schema: %{type: "string"}
    }
  end

  defp sort_parameter(resource) do
    sort_keys = sort_keys(resource.reader)
    fields = Enum.map_join(sort_keys, ", ", &to_string/1)
    alternatives = Enum.map_join(sort_keys, "|", &(to_string(&1) |> Regex.escape()))

    %{
      name: "sort",
      in: "query",
      schema: %{type: "string", pattern: "^-?(?:#{alternatives})(?:,-?(?:#{alternatives}))*$"},
      description:
        "Comma-separated sort fields. Prefix a field with `-` for descending order. " <>
          "Allowed fields: #{fields}."
    }
  end

  def show_id_parameter do
    %{
      name: "id",
      in: "path",
      required: true,
      schema: %{
        type: "string",
        # JSON Schema uses ECMA regexes: `$` also matches before a final newline.
        # This negative lookahead requires the actual end without PCRE-only `\\z`.
        pattern:
          "^(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})(?![\\s\\S])"
      },
      description: "Full UUID, or the first 8 hex characters of a UUID (short id) for read-only member lookups."
    }
  end

  def uuid_id_parameter do
    %{
      name: "id",
      in: "path",
      required: true,
      schema: %{type: "string", format: "uuid"},
      description: "Full UUID required; short IDs are supported only for read-only member lookups."
    }
  end

  def relationship_parameter(resource) do
    %{
      name: "relationship",
      in: "path",
      required: true,
      schema: %{
        type: "string",
        enum: resource.json_api.relationships |> Map.keys() |> Enum.sort() |> Enum.map(&to_string/1)
      }
    }
  end

  defp sort_keys(reader) do
    if Code.ensure_loaded?(reader) and function_exported?(reader, :sort_keys, 0) do
      reader.sort_keys() |> Enum.sort()
    else
      [:id]
    end
  end
end
