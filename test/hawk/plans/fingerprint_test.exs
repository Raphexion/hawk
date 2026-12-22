defmodule Hawk.Plans.FingerprintTest do
  use ExUnit.Case, async: true

  alias Ecto.Changeset
  alias Hawk.Plans.Fingerprint
  alias Videdal.{Course, Enrollment, Student}

  defp insert(struct, changes, id), do: {:insert, struct, Changeset.change(struct, changes), %{struct | id: id}}
  defp update(record, changes), do: {:update, record, Changeset.change(record, changes), record}
  defp id, do: Ecto.UUID.generate()

  test "ignores new ids, references to them, clock times and write order" do
    student_id = id()

    writes = fn ->
      course_id = id()

      [
        insert(%Course{}, %{title: "Math"}, course_id),
        insert(%Enrollment{}, %{course_id: course_id, student_id: student_id}, id()),
        update(%Student{id: student_id}, %{deleted_at: DateTime.add(DateTime.utc_now(:second), Enum.random(1..9999))})
      ]
    end

    assert Fingerprint.build([], writes.()) == Fingerprint.build([], Enum.reverse(writes.()))
  end

  test "sees which record is referenced, changed or deleted, and the values replaced" do
    student = %Student{id: id(), name: "Ada"}

    variants = [
      [],
      [insert(%Enrollment{}, %{student_id: student.id}, id())],
      [insert(%Enrollment{}, %{student_id: id()}, id())],
      [update(student, %{name: "Bo"})],
      [update(student, %{name: "Cy"})],
      [update(%{student | name: "Eve"}, %{name: "Bo"})],
      [update(%{student | id: id()}, %{name: "Bo"})],
      [{:delete, student, Changeset.change(student), student}],
      [{:delete, %{student | name: "Eve"}, Changeset.change(student), student}],
      List.duplicate(insert(%Course{}, %{title: "Math"}, id()), 2),
      [insert(%Course{}, %{title: "Math"}, id())]
    ]

    fingerprints = Enum.map(variants, &Fingerprint.build([], &1))
    assert Enum.uniq(fingerprints) == fingerprints
  end
end
