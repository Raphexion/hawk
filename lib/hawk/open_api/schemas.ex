defmodule Hawk.OpenApi.Schemas do
  @moduledoc false

  # Builds JSON Schema documents and reusable schemas from normalized resources.
  # Routing, HTTP operations, and component extraction stay in Hawk.OpenApi.

  def data_schema(resource), do: document_schema(schema_ref(resource))

  defp document_schema(data) do
    %{
      type: "object",
      required: [:data],
      properties: Map.put(document_properties(), :data, data)
    }
  end

  defp document_properties do
    %{
      links: links_ref(),
      included: %{type: "array", items: included_resource_ref()},
      meta: meta_ref()
    }
  end

  def relationship_document_schema(resource) do
    %{
      type: "object",
      required: [:data, :links],
      properties: Map.put(document_properties(), :data, %{anyOf: relationship_data_schemas(resource, :linkage)})
    }
  end

  def related_document_schema(resource) do
    document_schema(%{anyOf: relationship_data_schemas(resource, :related)})
  end

  # Sorted by relationship name so the union is stable across builds:
  # atom-keyed map iteration order is not.
  defp relationship_data_schemas(resource, representation) do
    resource.json_api.relationships
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {name, metadata} ->
      source = Map.get(metadata, :source, name)

      case resolve_relationship_target(resource, source) do
        {related_type, :one} ->
          [relationship_data_schema(related_type, :one, representation), %{type: "null"}]

        {related_type, :many} ->
          [relationship_data_schema(related_type, :many, representation)]

        nil ->
          []
      end
    end)
    |> Enum.uniq()
  end

  defp relationship_data_schema(related_type, :one, :linkage),
    do: required_resource_identifier_object_schema(related_type)

  defp relationship_data_schema(related_type, :many, :linkage) do
    %{type: "array", items: required_resource_identifier_object_schema(related_type)}
  end

  defp relationship_data_schema(related_type, :one, :related),
    do: related_resource_data_schema(related_type)

  defp relationship_data_schema(related_type, :many, :related) do
    %{type: "array", items: related_resource_data_schema(related_type)}
  end

  defp resource_identifier_object_schema(related_type) do
    %{
      type: "object",
      properties: %{
        type: %{type: "string", enum: [related_type]},
        id: %{type: "string"}
      }
    }
  end

  defp required_resource_identifier_object_schema(related_type) do
    related_type
    |> resource_identifier_object_schema()
    |> Map.put(:required, [:type, :id])
  end

  defp related_resource_data_schema(related_type) do
    %{
      type: "object",
      required: [:type, :id],
      properties: %{
        type: %{type: "string", enum: [related_type]},
        id: %{type: "string"},
        attributes: %{type: "object", additionalProperties: true},
        relationships: %{type: "object", additionalProperties: true}
      }
    }
  end

  def array_schema(resource) do
    document_schema(%{type: "array", items: schema_ref(resource)})
  end

  def write_document_schema(resource, capability) do
    data_properties = %{
      type: %{type: "string", enum: [resource.json_api.type]},
      attributes: %{
        type: "object",
        additionalProperties: false,
        properties: writable_attributes(resource, capability)
      },
      relationships: %{
        type: "object",
        additionalProperties: false,
        properties: writable_relationships(resource, capability)
      }
    }

    data_properties =
      data_properties
      |> put_required_fields(:attributes, required_fields(resource, :attributes, capability))
      |> put_required_fields(:relationships, required_fields(resource, :relationships, capability))

    data_properties =
      if capability == :updatable do
        Map.put(data_properties, :id, %{type: "string", format: "uuid"})
      else
        data_properties
      end

    required = if capability == :updatable, do: [:type, :id], else: [:type]

    required =
      required ++
        Enum.filter([:attributes, :relationships], fn container ->
          Map.get(data_properties[container], :required, []) != []
        end)

    %{
      type: "object",
      required: [:data],
      properties: %{
        data: %{
          type: "object",
          required: required,
          properties: data_properties
        }
      }
    }
  end

  def action_document_schema(metadata) do
    %{
      type: "object",
      required: [:meta],
      properties: %{
        meta: %{
          type: "object",
          properties: action_meta_properties(metadata)
        }
      }
    }
  end

  defp action_meta_properties(metadata) do
    metadata
    |> Map.get(:params, %{})
    |> Map.new(fn {name, field_metadata} ->
      {name, field_schema(Map.get(field_metadata, :type), field_metadata)}
    end)
  end

  def components(resources) do
    resource_schemas = Map.new(resources, &{schema_name(&1), resource_schema(&1)})

    Map.merge(resource_schemas, %{
      JsonApiError: error_schema(),
      JsonApiErrorDocument: error_document_schema(),
      JsonApiIncludedResource: included_resource_schema(resources),
      JsonApiLinks: links_schema(),
      JsonApiMeta: meta_schema()
    })
  end

  defp resource_schema(resource) do
    %{
      type: "object",
      required: [:type, :id],
      "x-resource-type": resource.json_api.type,
      properties: %{
        type: %{type: "string", enum: [resource.json_api.type]},
        id: %{type: "string"},
        attributes: %{type: "object", properties: attribute_properties(resource)},
        relationships: %{type: "object", properties: relationship_properties(resource)},
        links: links_ref()
      }
    }
    |> put_optional(:"x-resource-group", resource.json_api, :group)
    |> put_optional(:description, resource.json_api, :doc)
  end

  defp attribute_properties(resource) do
    Map.new(resource.json_api.attributes, fn {name, metadata} ->
      {name, field_schema(attribute_type(resource, name, metadata), metadata)}
    end)
  end

  defp relationship_properties(resource) do
    Map.new(resource.json_api.relationships, fn {name, metadata} ->
      {name, relationship_schema(resource, name, metadata, true)}
    end)
  end

  defp writable_attributes(resource, capability) do
    allowed = Map.fetch!(resource.json_api, capability)

    resource.json_api.attributes
    |> Map.take(allowed)
    |> Map.new(fn {name, metadata} ->
      {name, field_schema(attribute_type(resource, name, metadata), metadata)}
    end)
  end

  defp writable_relationships(resource, capability) do
    allowed = Map.fetch!(resource.json_api, capability)

    resource.json_api.relationships
    |> Map.take(allowed)
    |> Map.new(fn {name, metadata} ->
      {name, relationship_schema(resource, name, metadata, false)}
    end)
  end

  defp required_fields(resource, field_type, capability) do
    operation = if capability == :creatable, do: :create, else: :update

    resource.json_api
    |> Map.fetch!(field_type)
    |> Map.take(Map.fetch!(resource.json_api, capability))
    |> Enum.filter(fn {_name, metadata} -> operation in Map.get(metadata, :required, []) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
    |> case do
      [] -> nil
      fields -> fields
    end
  end

  defp put_required_fields(properties, _field, nil), do: properties

  defp put_required_fields(properties, field, required) do
    update_in(properties, [field], &Map.put(&1, :required, required))
  end

  defp attribute_type(resource, name, metadata) do
    source = Map.get(metadata, :source, name)
    resource.model.__schema__(:type, source)
  end

  defp relationship_schema(resource, name, metadata, include_links?) do
    source = Map.get(metadata, :source, name)

    case resolve_relationship_target(resource, source) do
      nil ->
        # Association not resolvable (e.g. a projection over an internal
        # shape); fall back to a generic object so the spec still renders.
        field_schema(:map, metadata)

      {related_type, cardinality} ->
        relationship_object_schema(related_type, cardinality, include_links?, metadata)
        |> put_optional(:description, metadata, :doc)
        |> put_relationship_example(metadata)
        |> Map.merge(Map.get(metadata, :schema, %{}))
    end
  end

  defp resolve_relationship_target(resource, source) do
    case resource.model.__schema__(:association, source) do
      %{related: related, cardinality: cardinality} ->
        {Hawk.JsonApi.Schema.metadata(related, resource.presentation).type, cardinality}

      _no_association ->
        nil
    end
  end

  defp relationship_object_schema(related_type, :one, include_links?, metadata) do
    identifier = required_resource_identifier_object_schema(related_type)
    # Read linkage may be null after policy filtering even when writes require
    # a parent. Nullability here constrains submitted linkage, not visibility.
    data =
      if include_links? or Map.get(metadata, :nullable, true),
        do: %{anyOf: [identifier, %{type: "null"}]},
        else: identifier

    relationship_object(%{data: data}, include_links?)
  end

  defp relationship_object_schema(related_type, :many, include_links?, _metadata) do
    properties = %{
      data: %{
        type: "array",
        items: required_resource_identifier_object_schema(related_type)
      }
    }

    relationship_object(properties, include_links?)
  end

  defp relationship_object(properties, true) do
    %{type: "object", properties: Map.put(properties, :links, links_ref())}
  end

  defp relationship_object(properties, false) do
    %{type: "object", required: [:data], properties: properties}
  end

  defp field_schema(type, metadata) do
    type
    |> openapi_type()
    |> put_optional(:description, metadata, :doc)
    |> put_schema_example(metadata)
    |> Map.merge(Map.get(metadata, :schema, %{}))
    |> nullable_schema(metadata)
  end

  defp nullable_schema(schema, %{nullable: true}) do
    Map.update!(schema, :type, &Enum.uniq(List.wrap(&1) ++ ["null"]))
  end

  defp nullable_schema(schema, _metadata), do: schema

  defp openapi_type(:map), do: %{type: "object", additionalProperties: true}
  defp openapi_type({:map, type}), do: %{type: "object", additionalProperties: openapi_type(type)}
  defp openapi_type({:array, type}), do: %{type: "array", items: openapi_type(type)}
  defp openapi_type(:date), do: %{type: "string", format: "date"}

  defp openapi_type(type) when type in [:utc_datetime, :utc_datetime_usec],
    do: %{type: "string", format: "date-time"}

  defp openapi_type(:integer), do: %{type: "integer"}
  defp openapi_type(:id), do: %{type: "integer"}
  defp openapi_type(:boolean), do: %{type: "boolean"}
  defp openapi_type(:float), do: %{type: "number"}
  defp openapi_type(_type), do: %{type: "string"}

  defp links_schema do
    %{
      type: "object",
      properties: %{
        self: %{type: "string"},
        related: %{type: "string"}
      }
    }
  end

  defp links_ref, do: %{"$ref": "#/components/schemas/JsonApiLinks"}

  defp included_resource_schema(resources) do
    schema = included_resource_schema()

    case resources do
      [] ->
        schema

      resources ->
        types = resources |> Enum.map(& &1.json_api.type) |> Enum.uniq() |> Enum.sort()
        known = resources |> Enum.sort_by(& &1.json_api.type) |> Enum.map(&schema_ref/1) |> Enum.uniq()
        # Only unknown types can use the generic branch: otherwise it would
        # swallow invalid known resources and erase the union's guarantees.
        fallback = %{properties: %{type: %{not: %{enum: types}}}}
        Map.put(schema, :anyOf, known ++ [fallback])
    end
  end

  defp included_resource_schema do
    %{
      type: "object",
      required: [:type, :id],
      properties: %{
        type: %{type: "string"},
        id: %{type: "string"},
        attributes: %{type: "object", additionalProperties: true},
        relationships: %{type: "object", additionalProperties: true},
        links: links_ref()
      }
    }
  end

  defp included_resource_ref,
    do: %{"$ref": "#/components/schemas/JsonApiIncludedResource"}

  defp meta_schema do
    %{
      type: "object",
      additionalProperties: true,
      properties: %{
        page: %{
          type: "object",
          required: [:size, :number, :count],
          properties: %{
            size: %{anyOf: [%{type: "integer"}, %{type: "null"}]},
            number: %{type: "integer"},
            count: %{type: "integer"},
            has_more: %{type: "boolean"},
            next_cursor: %{type: "string"},
            total_count: %{type: "integer"}
          }
        }
      }
    }
  end

  defp meta_ref, do: %{"$ref": "#/components/schemas/JsonApiMeta"}

  defp error_document_schema do
    %{
      type: "object",
      required: [:errors],
      properties: %{
        errors: %{type: "array", items: %{"$ref": "#/components/schemas/JsonApiError"}}
      }
    }
  end

  def error_document_ref, do: %{"$ref": "#/components/schemas/JsonApiErrorDocument"}

  defp error_schema do
    %{
      type: "object",
      required: [:status, :code, :title, :detail],
      properties: %{
        status: %{type: "string"},
        code: %{type: "string"},
        title: %{type: "string"},
        detail: %{type: "string"}
      }
    }
  end

  defp schema_ref(resource), do: %{"$ref": "#/components/schemas/#{schema_name(resource)}"}

  defp schema_name(resource) do
    resource.model |> Module.split() |> List.last() |> Kernel.<>("Resource") |> String.to_atom()
  end

  defp put_optional(target, key, source, source_key) do
    case Map.fetch(source, source_key) do
      {:ok, nil} -> target
      {:ok, value} -> Map.put(target, key, value)
      :error -> target
    end
  end

  defp put_schema_example(schema, metadata) do
    case Map.fetch(metadata, :example) do
      {:ok, example} -> Map.put(schema, :examples, [example])
      :error -> schema
    end
  end

  # Relationship examples describe the `data` payload, not its wrapper.
  # JSON Schema examples must include that wrapper to match the emitted schema.
  defp put_relationship_example(schema, metadata) do
    case Map.fetch(metadata, :example) do
      {:ok, example} -> Map.put(schema, :examples, [%{data: example}])
      :error -> schema
    end
  end
end
