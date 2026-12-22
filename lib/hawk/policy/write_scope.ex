defmodule Hawk.Policy.WriteScope do
  @moduledoc false

  # Evaluates a scoped write rule with the resource reader's own filters, so a
  # write rule and a read rule naming the same filter always mean the same thing.
  #
  # Two rows matter: the stored row (may the caller touch it?) and the candidate
  # row the write would produce (may it end up like this?). The candidate is
  # passed to the database as a CTE standing in for the resource table. Nothing
  # is written, so forms and dry-runs get the same answer as a commit.

  import Ecto.Query

  alias Ecto.Changeset
  alias Hawk.MutationContext

  @candidate "hawk_write_candidate"

  @spec allowed?(MutationContext.t(), module(), Hawk.Filter.t()) :: boolean()
  def allowed?(%MutationContext{} = context, reader, filter) do
    validate_reader!(reader)

    case checks(context, reader, filter) do
      :denied -> false
      query -> reader.repo().exists?(query)
    end
  end

  defp checks(%MutationContext{operation: :create} = context, reader, filter),
    do: candidate_query(context, reader, filter)

  defp checks(%MutationContext{changeset: %{changes: changes}} = context, reader, filter)
       when map_size(changes) == 0,
       do: stored_query(context, reader, filter)

  defp checks(%MutationContext{} = context, reader, filter) do
    case stored_query(context, reader, filter) do
      :denied -> :denied
      stored -> context |> candidate_query(reader, filter) |> where(exists(subquery(stored)))
    end
  end

  # The row is looked up again instead of trusting the struct, which may be stale.
  defp stored_query(%MutationContext{model: %schema{} = model}, reader, filter) do
    key = Ecto.primary_key!(model)

    if Enum.any?(key, fn {_field, value} -> is_nil(value) end) do
      :denied
    else
      from(row in schema, as: :root, where: ^key)
      |> reader.write_scope_query(filter)
      |> select_one()
    end
  end

  defp candidate_query(%MutationContext{model: %schema{}, changeset: changeset}, reader, filter) do
    row = Changeset.apply_changes(changeset)
    columns = Map.new(schema.__schema__(:fields), &{schema.__schema__(:field_source, &1), &1})
    values = Map.new(columns, fn {column, field} -> {column, Map.fetch!(row, field)} end)
    types = Map.new(columns, fn {column, field} -> {column, schema.__schema__(:type, field)} end)

    candidate = from(row in values([values], types), select: map(row, ^Map.keys(columns)))

    from(row in {@candidate, schema}, as: :root)
    |> without_schema_prefix()
    |> with_cte(@candidate, as: ^candidate)
    |> reader.write_scope_query(filter)
    |> select_one()
  end

  # A CTE has no database prefix, but `from` copies the schema's.
  defp without_schema_prefix(%Ecto.Query{from: from} = query), do: %{query | from: %{from | prefix: nil}}

  defp select_one(query), do: query |> exclude(:select) |> select([root: _row], 1)

  defp validate_reader!(reader) do
    unless Code.ensure_loaded?(reader) and function_exported?(reader, :write_scope_query, 2) do
      raise ArgumentError,
            "scoped write rules need a Hawk.Reader.Resource to evaluate their filters, " <>
              "but #{inspect(reader)} is not one; pass `use Hawk.Policy, reader: MyReader` " <>
              "when the reader is not the policy's sibling"
    end
  end
end
