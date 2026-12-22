defmodule Hawk.Plans.Operation do
  @moduledoc false

  # Parses one plan op, with atom or string keys, and checks it against
  # `Hawk.Plans.Spec`. Attributes and relationships go through the JSON:API
  # request parser, so a plan can write exactly what an HTTP client can.

  alias Hawk.JsonApi.Request
  alias Hawk.JsonApi.Schema
  alias Hawk.Plans.{Registry, Spec}

  @kinds %{"create" => :create, "update" => :update, "delete" => :delete, "action" => :action}
  @keys %{
    create: ~w(op resource attrs relationships comment),
    update: ~w(op resource id attrs relationships comment),
    delete: ~w(op resource id comment),
    action: ~w(op resource id action params comment)
  }

  @type t :: %{
          op: :create | :update | :delete | :action,
          resource: module(),
          id: String.t() | nil,
          attrs: map() | nil,
          action: String.t() | nil,
          params: map() | nil
        }

  @spec parse(term(), atom()) :: {:ok, t()} | {:error, term()}
  def parse(op, step) when is_map(op) and not is_struct(op) do
    op = stringify_keys(op)

    with {:ok, kind} <- kind(op),
         :ok <- known_keys(op, kind),
         {:ok, resource} <- resource(op),
         {:ok, offered} <- offered(resource, kind, op) do
      build(kind, op, resource, offered)
    end
    |> tag_step(step)
  end

  def parse(_op, step), do: tag_step({:invalid, "must be an object"}, step)

  defp tag_step({:invalid, message}, step), do: {:error, {:invalid_op, step, message}}
  defp tag_step(result, _step), do: result

  defp kind(op) do
    case Map.fetch(@kinds, to_string_or_nil(op["op"])) do
      {:ok, kind} -> {:ok, kind}
      :error -> {:invalid, "op must be one of create, update, delete or action, got: #{inspect(op["op"])}"}
    end
  end

  defp known_keys(op, kind) do
    case Map.keys(op) -- Map.fetch!(@keys, kind) do
      [] -> :ok
      unknown -> {:invalid, "#{kind} does not accept #{Enum.map_join(unknown, ", ", &inspect/1)}"}
    end
  end

  defp resource(%{"resource" => type}) when is_binary(type) do
    case Registry.resolve(type) do
      {:ok, resource} -> {:ok, resource}
      :error -> {:error, {:unknown_resource, type}}
    end
  end

  defp resource(_op), do: {:invalid, "resource must be a JSON:API type"}

  defp offered(resource, kind, op) do
    name = op["action"]

    resource
    |> Spec.operations()
    |> Enum.find(&(&1.op == kind and (kind != :action or &1.name == name)))
    |> case do
      nil when kind == :action -> {:invalid, "#{op["resource"]} does not offer action #{inspect(name)}"}
      nil -> {:invalid, "#{op["resource"]} does not offer #{kind}"}
      offered -> {:ok, offered}
    end
  end

  defp build(:create, op, resource, _offered) do
    with {:ok, attrs} <- attrs(op, resource, :creatable), do: {:ok, operation(:create, resource, attrs: attrs)}
  end

  defp build(:update, op, resource, _offered) do
    with {:ok, id} <- id(op),
         {:ok, attrs} <- attrs(op, resource, :updatable) do
      {:ok, operation(:update, resource, id: id, attrs: attrs)}
    end
  end

  defp build(:delete, op, resource, _offered) do
    with {:ok, id} <- id(op), do: {:ok, operation(:delete, resource, id: id)}
  end

  defp build(:action, op, resource, offered) do
    with {:ok, id} <- id(op),
         {:ok, params} <- object(op, "params"),
         :ok <- known_params(params, offered) do
      params = Hawk.Actions.atomize_params(params, offered)
      {:ok, operation(:action, resource, id: id, action: offered.name, params: params)}
    end
  end

  defp operation(kind, resource, fields) do
    Map.merge(%{op: kind, resource: resource, id: nil, attrs: nil, action: nil, params: nil}, Map.new(fields))
  end

  defp id(op), do: contract(fn -> Request.validate_uuid!(op["id"]) end)

  defp known_params(params, offered) do
    case Map.keys(params) -- Enum.map(Map.keys(offered.params), &to_string/1) do
      [] -> :ok
      unknown -> {:invalid, "unknown param #{Enum.map_join(unknown, ", ", &inspect/1)}"}
    end
  end

  defp attrs(op, resource, capability) do
    model = resource.__hawk_resource__(:model)
    adapter = resource.__hawk_resource__(:json_api)
    json_api = Schema.metadata(adapter)

    with {:ok, attributes} <- object(op, "attrs"),
         {:ok, relationships} <- object(op, "relationships"),
         {:ok, relationships} <- linkage(relationships, model, json_api) do
      data = %{
        "type" => json_api.type,
        "id" => op["id"],
        "attributes" => attributes,
        "relationships" => relationships
      }

      contract(fn ->
        Request.validate_document!(%{"data" => data}, model, capability, json_api: adapter)
        Request.attributes(%{"data" => data}, model, capability, json_api: adapter)
      end)
    end
  end

  # A plan names a related record by id alone: the spec already gives its type.
  defp linkage(relationships, model, json_api) do
    Enum.reduce_while(relationships, {:ok, %{}}, fn {name, id}, {:ok, linkage} ->
      if is_nil(id) or is_binary(id) do
        data = id && %{"type" => related_type(model, json_api, name), "id" => id}
        {:cont, {:ok, Map.put(linkage, name, %{"data" => data})}}
      else
        {:halt, {:invalid, "relationship #{name} must be the id of the related record, or null"}}
      end
    end)
  end

  # An unknown relationship has no type; the request parser rejects its name.
  defp related_type(model, json_api, name) do
    with {key, _metadata} <- Enum.find(json_api.relationships, fn {key, _} -> to_string(key) == name end),
         %{related: related} <- model.__schema__(:association, Schema.relationship_source!(json_api, key)) do
      Schema.metadata(related).type
    else
      _unknown -> nil
    end
  end

  # The request parser reports contract violations as ArgumentError.
  defp contract(fun) do
    {:ok, fun.()}
  rescue
    error in ArgumentError -> {:invalid, Exception.message(error)}
  end

  defp object(op, key) do
    case Map.get(op, key, %{}) do
      value when is_map(value) and not is_struct(value) -> {:ok, stringify_keys(value)}
      _other -> {:invalid, "#{key} must be an object"}
    end
  end

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {stringify_key(key), value} end)
  defp stringify_key(key) when is_atom(key) or is_binary(key), do: to_string(key)
  defp stringify_key(key), do: inspect(key)

  defp to_string_or_nil(value) when is_atom(value) or is_binary(value), do: to_string(value)
  defp to_string_or_nil(_value), do: nil
end
