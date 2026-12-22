defmodule Hawk.Errors do
  @moduledoc """
  Converts Hawk writer results into API- and UI-friendly error shapes.
  """

  alias Ecto.Changeset
  alias Hawk.Error
  alias Hawk.MutationContext

  @doc """
  Converts a Hawk error or writer result into a JSON:API error document
  (`%{errors: [...]}`) with client-visible `source.pointer`s.
  """
  def to_json_api(presentation, error_or_result) do
    %{errors: Enum.map(to_errors(presentation, error_or_result), &json_api_error/1)}
  end

  @doc """
  Normalizes a Hawk error or writer result into a list of `Hawk.Error` structs.
  """
  def to_errors(%Error{} = error), do: [error]
  def to_errors(_presentation, %Error{} = error), do: to_errors(error)

  def to_errors(_presentation, {:not_authorized, %MutationContext{} = context}) do
    [Map.fetch!(context.meta, :authorization_error)]
  end

  def to_errors(presentation, {:invalid, %MutationContext{} = context}) do
    model = context.model
    Enum.map(context.changeset.errors, &validation_error(&1, model, presentation))
  end

  def to_errors(_presentation, {:error, message}) when is_binary(message), do: [Error.error(message)]

  @doc """
  Converts a Hawk writer result into a LiveView-friendly error shape
  (`{:error, %{field | :base => [messages]}}`).
  """
  def to_live_view({:invalid, %MutationContext{} = context}) do
    {:error, changeset_errors(context.changeset)}
  end

  def to_live_view({:not_authorized, %MutationContext{} = context}) do
    error = Map.fetch!(context.meta, :authorization_error)
    {:error, %{base: [error.detail]}}
  end

  def to_live_view({:error, message}) when is_binary(message), do: {:error, %{base: [message]}}

  defp json_api_error(%Error{} = error) do
    %{
      status: to_string(error.status),
      code: to_string(error.code),
      title: error.title,
      detail: error.detail
    }
    |> put_optional(:source, error.source)
  end

  defp validation_error({field, {message, opts}}, model, presentation) do
    {pointer, opts} = Keyword.pop(opts, :hawk_pointer)
    pointer = pointer || Hawk.JsonApi.Schema.external_pointer(model, field, presentation)
    Error.invalid(pointer, interpolate(message, opts))
  end

  defp put_optional(map, _key, nil), do: map
  defp put_optional(map, key, value), do: Map.put(map, key, value)

  defp changeset_errors(%Changeset{} = changeset) do
    Map.new(changeset.errors, fn {field, {message, opts}} ->
      {field, [interpolate(message, Keyword.delete(opts, :hawk_pointer))]}
    end)
  end

  @doc false
  # Converts only the values the message names: the other opts may hold any term.
  def interpolate(message, opts) do
    Enum.reduce(opts, message, fn {key, value}, acc ->
      placeholder = "%{#{key}}"
      if String.contains?(acc, placeholder), do: String.replace(acc, placeholder, display(value)), else: acc
    end)
  end

  defp display(values) when is_list(values), do: Enum.map_join(values, ", ", &display/1)

  defp display(value) do
    to_string(value)
  rescue
    Protocol.UndefinedError -> inspect(value)
  end
end
