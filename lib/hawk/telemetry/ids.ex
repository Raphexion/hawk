defmodule Hawk.Telemetry.Ids do
  @moduledoc false

  # Decides which ids an event may carry. Ids come from what the schema declares,
  # its primary key and belongs_to keys, not from field names. Values must look
  # generated (an integer or a UUID), so that a natural key such as an email or a
  # national number stays out.

  alias Hawk.Filter

  @doc "The ids a loaded or proposed record carries."
  def record(%module{} = model) do
    for field <- fields(module), generated?(value = Map.get(model, field)), into: %{}, do: {field, value}
  end

  def record(_other), do: %{}

  @doc "The ids a filter asks for by equality."
  def filter(schema, filter) do
    filter = Filter.normalize(filter)
    allowed = fields(schema)
    for {field, value} <- equalities(filter), field in allowed, generated?(value), into: %{}, do: {field, value}
  end

  @doc "The caller's identity and the ids that scope what they can reach."
  def caller(identity, scopes) do
    hidden = hidden_names()

    scopes =
      for {name, value} <- scopes(scopes),
          :scopes not in hidden,
          name not in hidden,
          id_name?(name),
          generated?(value),
          into: %{},
          do: {name, value}

    caller = if scopes == %{}, do: %{}, else: %{scopes: scopes}
    if :identity not in hidden and generated?(identity), do: Map.put(caller, :identity, identity), else: caller
  end

  defp fields(schema) do
    if schema?(schema) do
      references =
        for name <- schema.__schema__(:associations),
            %Ecto.Association.BelongsTo{} = association <- [schema.__schema__(:association, name)],
            not hidden?(association.related, association.related_key),
            do: association.owner_key

      Enum.reject(schema.__schema__(:primary_key) ++ references, &hidden?(schema, &1))
    else
      []
    end
  end

  defp hidden?(schema, field) do
    field in hidden_names() or
      (schema?(schema) and
         (field in schema.__schema__(:redact_fields) or
            (function_exported?(schema, :__hawk_hidden_from_traces__, 0) and
               field in schema.__hawk_hidden_from_traces__())))
  end

  defp schema?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1)

  defp hidden_names do
    case Application.get_env(:hawk, :tracing) do
      [hide: names] when is_list(names) -> names
      _other -> []
    end
  end

  # Only branches that must all hold: an `or` does not name one record.
  defp equalities({:and, left, right}), do: equalities(left) ++ equalities(right)
  defp equalities(filter) when is_map(filter), do: for({field, {:eq, value}} <- filter, do: {field, value})
  defp equalities(filter) when filter in [:all, :none], do: []
  defp equalities({:or, _left, _right}), do: []

  defp scopes(scopes) when is_map(scopes) and not is_struct(scopes), do: scopes
  defp scopes(_other), do: %{}

  # Scopes have no schema to consult, so their name has to say it.
  defp id_name?(name), do: is_atom(name) and name |> Atom.to_string() |> String.ends_with?("_id")

  defp generated?(value) when is_integer(value), do: true
  defp generated?(<<_::binary-size(36)>> = value), do: match?({:ok, _uuid}, Ecto.UUID.cast(value))
  defp generated?(_value), do: false
end
