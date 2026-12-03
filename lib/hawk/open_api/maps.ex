defmodule Hawk.OpenApi.Maps do
  @moduledoc false

  # Small map helpers shared by the OpenAPI builders.

  # Copies `source[source_key]` into `target` under `key` when it is present and not nil.
  def put_optional(target, key, source, source_key) do
    case Map.fetch(source, source_key) do
      {:ok, nil} -> target
      {:ok, value} -> Map.put(target, key, value)
      :error -> target
    end
  end
end
