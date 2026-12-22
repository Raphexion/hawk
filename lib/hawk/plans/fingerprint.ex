defmodule Hawk.Plans.Fingerprint do
  @moduledoc false

  # Identifies what a plan did: its steps, the records they name as they were
  # loaded, and every write that crossed `Hawk.RepositoryBoundary`, including
  # writes made inside actions.
  #
  # Two runs of an unchanged plan must match, so writes leave out what differs
  # each time: ids of new records and clock times. Values that the schema
  # autogenerates never reach the changeset.

  alias Ecto.Changeset

  @spec build([Hawk.Multi.step()], [Hawk.RepositoryBoundary.write()]) :: String.t()
  def build(steps, writes) do
    new_records = for {:insert, _before, _changeset, record} <- writes, into: MapSet.new(), do: key(record)

    # Rows an action reads without an order can be written in any order.
    writes = writes |> Enum.map(&write(&1, new_records)) |> Enum.sort()

    {Enum.map(steps, &step/1), writes}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp step(step) do
    {step.op, step.resource, step.action, plain(step.model), plain(step.attrs), plain(step.params)}
  end

  defp write({operation, before, changeset, record}, new_records) do
    {operation, source(record), row_id(record, new_records), old_values(operation, before, changeset),
     new_values(operation, changeset, new_records)}
  end

  defp row_id(record, new_records) do
    if MapSet.member?(new_records, key(record)), do: "new", else: plain(elem(key(record), 1))
  end

  defp old_values(:insert, _before, _changeset), do: nil
  defp old_values(:delete, before, _changeset), do: before |> plain() |> without_clock_times(before)

  defp old_values(:update, before, changeset) do
    before |> Map.take(Map.keys(changeset.changes)) |> reject_clock_times() |> plain()
  end

  defp new_values(:delete, _changeset, _new_records), do: nil

  defp new_values(_operation, %Changeset{} = changeset, new_records) do
    schema = changeset.data.__struct__

    changeset.changes
    |> reject_clock_times()
    |> Map.new(fn {field, value} ->
      if MapSet.member?(new_records, {referenced_source(schema, field), [value]}),
        do: {field, "new"},
        else: {field, value}
    end)
    |> plain()
  end

  defp referenced_source(schema, field) do
    Enum.find_value(schema.__schema__(:associations), fn name ->
      case schema.__schema__(:association, name) do
        %Ecto.Association.BelongsTo{owner_key: ^field, related: related} -> related.__schema__(:source)
        _other -> nil
      end
    end)
  end

  defp key(%schema{} = record), do: {source(record), Enum.map(schema.__schema__(:primary_key), &Map.get(record, &1))}
  defp source(%schema{}), do: schema.__schema__(:source)

  defp without_clock_times(plain, record) do
    clock_fields = for {field, value} <- Map.from_struct(record), clock_time?(value), do: to_string(field)
    Map.drop(plain, clock_fields)
  end

  defp reject_clock_times(map), do: Map.reject(map, fn {_field, value} -> clock_time?(value) end)

  defp clock_time?(%module{}), do: module in [DateTime, NaiveDateTime, Time]
  defp clock_time?(_value), do: false

  # Plain terms, so that a plan matches itself after a round trip through JSON.
  defp plain(value) when is_boolean(value) or is_nil(value), do: value
  defp plain(value) when is_atom(value), do: Atom.to_string(value)
  defp plain(%Changeset{} = changeset), do: [plain(changeset.action), plain(changeset.changes)]
  defp plain(%Decimal{} = value), do: value |> Decimal.normalize() |> Decimal.to_string(:normal)
  defp plain(%module{} = value) when module in [Date, Time, DateTime, NaiveDateTime], do: module.to_iso8601(value)

  defp plain(%module{} = value) do
    if function_exported?(module, :__schema__, 1),
      do: value |> Map.take(module.__schema__(:fields)) |> plain(),
      else: value |> Map.from_struct() |> plain()
  end

  defp plain(value) when is_map(value), do: Map.new(value, fn {key, item} -> {plain(key), plain(item)} end)
  defp plain(value) when is_list(value), do: Enum.map(value, &plain/1)
  defp plain(value) when is_tuple(value), do: value |> Tuple.to_list() |> plain()
  defp plain(value), do: value
end
