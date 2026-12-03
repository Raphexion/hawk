defmodule Hawk.OpenApi do
  @moduledoc """
  Composes OpenAPI specifications from Hawk JSON:API resource declarations.
  """

  alias Hawk.JsonApi.Routes
  alias Hawk.OpenApi.{Parameters, Schemas}

  @doc """
  Composes an OpenAPI 3.1 spec map from resource facades or a
  `Hawk.JsonApi.Registry` module.

  Resources with `json_api: false` are omitted. This is the function behind
  `mix hawk.openapi` and `Hawk.OpenApi.Controller`; call it directly only when
  you need the spec as data.

  ## Options

    * `:title` (required) — the info title. The host app must name its API; Hawk
      does not pick one. OpenAPI requires `info.title`.
    * `:version` — the info version (default `"1.0.0"`).
    * `:description` — optional host-owned API description.
    * `:contact` — optional OpenAPI contact object.
    * `:license` — the `info.license` object. Accepts a string (rendered as
      `%{name: string}`) or a `%{name: ..., url: ...}` map; omitted when not set.
      Hawk is a library and does not choose a license for the host app.
    * `:servers` — the servers list (default `[%{url: "/"}]`).
    * `:security` — the top-level security list (default `[]`).
    * `:security_schemes` — named OpenAPI security scheme definitions (default `%{}`).
    * `:path_prefix` — a prefix applied to every path (default `""`).
    * `:extra_paths` — application-owned OpenAPI path items merged into the
      generated resource paths (default `%{}`).
  """
  def spec(resources, opts \\ [])

  def spec(registry, opts) when is_atom(registry) do
    registry |> Hawk.JsonApi.Registry.resources() |> spec(opts)
  end

  def spec(resources, opts) when is_list(resources) do
    presentation = Keyword.get(opts, :presentation)
    resources = resources |> Enum.map(&normalize_resource(&1, presentation)) |> Enum.reject(&is_nil/1)

    title =
      Keyword.get(opts, :title) ||
        raise ArgumentError, "Hawk.OpenApi.spec/2 requires :title — the host app must name its API"

    info =
      %{
        title: title,
        version: Keyword.get(opts, :version, "1.0.0")
      }
      |> maybe_put_license(Keyword.get(opts, :license))
      |> put_metadata(Map.new(opts), :description, :description)
      |> put_metadata(Map.new(opts), :contact, :contact)

    components =
      %{schemas: Schemas.components(resources)}
      |> maybe_put_security_schemes(Keyword.get(opts, :security_schemes, %{}))

    %{
      openapi: "3.1.0",
      info: info,
      servers: Keyword.get(opts, :servers, [%{url: "/"}]),
      security: Keyword.get(opts, :security, []),
      tags: tags(resources),
      paths:
        paths(resources, Keyword.get(opts, :path_prefix, ""))
        |> put_authentication_responses(Keyword.get(opts, :security, [])),
      components: components
    }
    |> Hawk.OpenApi.Components.extract()
    |> update_in([:paths], &Map.merge(&1, Keyword.get(opts, :extra_paths, %{})))
  end

  # `info.license` is the host app's choice, not Hawk's. Accept a name string
  # (rendered as `%{name: ...}`) or a full `%{name: ..., url: ...}` map.
  defp maybe_put_license(info, nil), do: info
  defp maybe_put_license(info, license) when is_binary(license), do: Map.put(info, :license, %{name: license})
  defp maybe_put_license(info, %{name: _} = license), do: Map.put(info, :license, license)

  defp maybe_put_security_schemes(components, schemes) when schemes == %{}, do: components
  defp maybe_put_security_schemes(components, schemes), do: Map.put(components, :securitySchemes, schemes)

  defp normalize_resource(module, presentation) when is_atom(module) do
    Code.ensure_compiled(module)

    if function_exported?(module, :__hawk_resource__, 1) do
      model = module.__hawk_resource__(:model)

      case json_api_metadata!(module, presentation) do
        nil ->
          nil

        json_api ->
          %{
            model: model,
            presentation: presentation,
            resource: module,
            reader: module.__hawk_resource__(:reader),
            json_api: json_api,
            capabilities: module.__hawk_resource__(:capabilities)
          }
      end
    end
  end

  defp json_api_metadata!(resource, presentation) do
    case resource.__hawk_resource__(:json_api) do
      false ->
        nil

      json_api ->
        case Hawk.JsonApi.Presentation.adapter(presentation, resource.__hawk_resource__(:model)) do
          nil -> json_api.__hawk_json_api__()
          adapter -> adapter.__hawk_json_api__()
        end
    end
  end

  defp tags(resources) do
    resources
    |> Enum.map(&tag_object(&1.json_api))
    |> dedupe_tags()
    |> Enum.sort_by(& &1[:name])
    |> Enum.map(&maybe_put_description/1)
  end

  defp tag_object(json_api) do
    %{
      name: Map.get(json_api, :tag, json_api.type),
      description: Map.get(json_api, :tag_description)
    }
  end

  # Multiple resources can share a tag name. Collapse them to one entry per
  # name, preferring an entry that carries a description over one without.
  defp dedupe_tags(tags) do
    tags
    |> Enum.group_by(& &1[:name])
    |> Enum.map(fn {_name, group} ->
      Enum.find(group, &(&1[:description] != nil)) || hd(group)
    end)
  end

  defp maybe_put_description(%{description: nil} = tag),
    do: %{tag | description: "JSON:API resources grouped under #{tag.name}."}

  defp maybe_put_description(tag), do: tag

  defp paths(resources, path_prefix) do
    Enum.reduce(resources, %{}, fn resource, paths ->
      Map.merge(paths, resource_paths(resource, path_prefix))
    end)
  end

  defp resource_paths(resource, path_prefix) do
    resource
    |> Routes.routes(path_prefix: path_prefix)
    |> Enum.flat_map(&operation_entries(resource, &1))
    |> Enum.reduce(%{}, fn {path, method, operation}, paths ->
      Map.update(paths, path, %{method => operation}, &Map.put(&1, method, operation))
    end)
  end

  defp operation_entries(resource, %{action: :action} = route) do
    resource.resource
    |> Hawk.Actions.all_actions()
    |> Enum.map(fn {name, metadata} ->
      route.path
      |> openapi_path()
      |> String.replace("{action}", name)
      |> then(&{&1, route.method, action_operation(resource, name, metadata)})
    end)
  end

  defp operation_entries(resource, route) do
    [{openapi_path(route.path), route.method, route_operation(resource, route)}]
  end

  defp route_operation(resource, %{action: :index}), do: index_operation(resource)
  defp route_operation(resource, %{action: :show}), do: show_operation(resource)

  defp route_operation(resource, %{action: :create}),
    do: write_operation(resource, :creatable, "Create #{resource_name(resource)}", 201)

  defp route_operation(resource, %{action: :update}) do
    write_operation(resource, :updatable, "Update #{resource_name(resource)}", 200,
      parameters: [Parameters.uuid_id_parameter()]
    )
  end

  defp route_operation(resource, %{action: :delete}), do: delete_operation(resource)
  defp route_operation(resource, %{action: :relationship}), do: relationship_operation(resource)
  defp route_operation(resource, %{action: :related}), do: related_operation(resource)

  defp openapi_path(path) do
    Regex.replace(~r/:([a-zA-Z_]+)/, path, "{\\1}")
  end

  defp index_operation(resource) do
    resource
    |> operation_metadata()
    |> Map.merge(%{
      operationId: "list#{pascalize(resource.json_api.type)}",
      summary: "List #{resource.json_api.type}",
      parameters: Parameters.index_parameters(resource),
      responses: responses(resource, 200, Schemas.array_schema(resource))
    })
  end

  defp show_operation(resource) do
    resource
    |> operation_metadata()
    |> Map.merge(%{
      operationId: "show#{pascalize(resource.json_api.type)}",
      summary: "Show #{resource_name(resource)}",
      parameters: [
        Parameters.show_id_parameter(),
        Parameters.include_parameter(resource),
        Parameters.fields_parameter(resource)
      ],
      responses: responses(resource, 200, Schemas.data_schema(resource))
    })
  end

  defp write_operation(resource, capability, summary, success_status, opts \\ []) do
    resource
    |> operation_metadata()
    |> Map.merge(%{
      operationId: "#{write_verb(capability)}#{pascalize(resource.json_api.type)}",
      summary: summary,
      parameters: Keyword.get(opts, :parameters, []),
      requestBody: request_body(resource, capability),
      responses: responses(resource, success_status, Schemas.data_schema(resource))
    })
  end

  defp delete_operation(resource) do
    resource
    |> operation_metadata()
    |> Map.merge(%{
      operationId: "delete#{pascalize(resource.json_api.type)}",
      summary: "Delete #{resource_name(resource)}",
      parameters: [Parameters.uuid_id_parameter()],
      responses: responses(resource, 204, nil)
    })
  end

  defp relationship_operation(resource) do
    resource
    |> operation_metadata()
    |> Map.merge(%{
      operationId: "show#{pascalize(resource.json_api.type)}Relationship",
      summary: "Show #{resource_name(resource)} relationship linkage",
      parameters: [Parameters.uuid_id_parameter(), Parameters.relationship_parameter(resource)],
      responses: responses(resource, 200, Schemas.relationship_document_schema(resource))
    })
  end

  defp related_operation(resource) do
    resource
    |> operation_metadata()
    |> Map.merge(%{
      operationId: "show#{pascalize(resource.json_api.type)}Related",
      summary: "Show #{resource_name(resource)} related resource",
      parameters: [
        Parameters.uuid_id_parameter(),
        Parameters.relationship_parameter(resource),
        Parameters.fields_parameter(resource)
      ],
      responses: responses(resource, 200, Schemas.related_document_schema(resource))
    })
  end

  defp action_operation(resource, name, metadata) do
    resource
    |> operation_metadata()
    |> Map.merge(%{
      operationId: "run#{pascalize(resource.json_api.type)}#{pascalize(name)}",
      summary: "Run #{name} for #{resource_name(resource)}",
      description: metadata[:doc] || "Run the #{name} action on this resource.",
      parameters: [Parameters.uuid_id_parameter()],
      requestBody: action_request_body(metadata),
      responses: responses(resource, 200, Schemas.data_schema(resource))
    })
  end

  # Builds a PascalCase identifier from a kebab-case JSON:API type or action
  # name (e.g. "course-rosters" -> "CourseRosters", "open-registration" ->
  # "OpenRegistration"). Used for OpenAPI `operationId`s, which must be unique
  # across the spec and are derived from the resource type plus the operation.
  defp pascalize(name) do
    name
    |> String.split("-")
    |> Enum.map_join(&String.capitalize/1)
  end

  defp write_verb(:creatable), do: "create"
  defp write_verb(:updatable), do: "update"

  defp operation_metadata(resource) do
    %{}
    |> Map.put(:tags, [Map.get(resource.json_api, :tag, resource.json_api.type)])
    |> put_metadata(resource.json_api, :group, :"x-resource-group")
    |> Map.put(:description, Map.get(resource.json_api, :doc, "JSON:API operations for #{resource.json_api.type}."))
    |> Map.put(:"x-resource-type", resource.json_api.type)
  end

  defp request_body(resource, capability) do
    %{
      required: true,
      content: %{
        "application/vnd.api+json" => %{
          schema: Schemas.write_document_schema(resource, capability)
        }
      }
    }
  end

  defp action_request_body(metadata) do
    %{
      required: true,
      content: %{
        "application/vnd.api+json" => %{
          schema: Schemas.action_document_schema(metadata)
        }
      }
    }
  end

  defp responses(_resource, success_status, success_schema) do
    success =
      if success_status == 204,
        do: %{description: "No content"},
        else: json_api_content(success_description(success_status), success_schema)

    %{
      Integer.to_string(success_status) => success,
      "400" => json_api_content("Invalid JSON:API request (parameters or document)", Schemas.error_document_ref()),
      "403" => json_api_content("Forbidden by authorization policy", Schemas.error_document_ref()),
      "404" => json_api_content("Resource not found", Schemas.error_document_ref()),
      "422" => json_api_content("Validation failed", Schemas.error_document_ref())
    }
    |> put_negotiation_responses()
  end

  defp put_authentication_responses(paths, security) do
    if Enum.any?(security, &(map_size(&1) > 0)) do
      Map.new(paths, fn {path, operations} ->
        {path,
         Map.new(operations, fn {method, operation} ->
           {method,
            update_in(operation.responses, fn responses ->
              Map.put(
                responses,
                "401",
                json_api_content("Missing or invalid credentials", Schemas.error_document_ref())
              )
            end)}
         end)}
      end)
    else
      paths
    end
  end

  defp put_negotiation_responses(responses) do
    responses
    |> Map.put("406", json_api_content("Not acceptable for JSON:API", Schemas.error_document_ref()))
    |> Map.put("415", json_api_content("Unsupported JSON:API media type", Schemas.error_document_ref()))
  end

  defp success_description(200), do: "JSON:API response"
  defp success_description(201), do: "JSON:API resource created"

  defp json_api_content(description, schema) do
    %{description: description, content: %{"application/vnd.api+json" => %{schema: schema}}}
  end

  # Use the model's singular name rather than guessing English inflections from
  # an arbitrary external type (entries, courses, status, people, ...).
  defp resource_name(resource) do
    Map.get_lazy(resource.json_api, :name, fn ->
      resource.model |> Module.split() |> List.last() |> Macro.underscore() |> String.replace("_", "-")
    end)
  end

  defp put_metadata(target, source, source_key, target_key, transform \\ & &1) do
    case Map.fetch(source, source_key) do
      {:ok, nil} -> target
      {:ok, value} -> Map.put(target, target_key, transform.(value))
      :error -> target
    end
  end
end
