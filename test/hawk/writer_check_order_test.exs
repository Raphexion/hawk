defmodule Hawk.WriterCheckOrderTest.Writer do
  use Hawk.Writer.Resource, model: Videdal.Course, repo: Videdal.Repo, policy: Videdal.Courses.Policy

  create do
    cast([:title, :school_id, :teacher_id])
    validate_required([:title, :school_id, :teacher_id])
    validate_changeset(&unique_title/1)
    validate_changeset(&move_to_other_school/1)
    authorize_relationships([:teacher])
  end

  update do
    cast([:title, :teacher_id])
    validate_changeset(&unique_title/1)
    authorize_relationships([:teacher])
  end

  delete(:default)

  defp unique_title(changeset) do
    send(self(), :validator_ran)
    Ecto.Changeset.unsafe_validate_unique(changeset, [:title, :school_id], Videdal.Repo)
  end

  # A validator may set values, so what it sets needs authorization too.
  defp move_to_other_school(changeset) do
    case Process.get(:move_to_school) do
      nil -> changeset
      school_id -> Ecto.Changeset.put_change(changeset, :school_id, school_id)
    end
  end
end

defmodule Hawk.WriterCheckOrderTest.Courses do
  def __hawk_resource__(key), do: Videdal.Courses.__hawk_resource__(key)
  defdelegate create(attrs, authority), to: Hawk.WriterCheckOrderTest.Writer
end

defmodule Hawk.WriterCheckOrderTest do
  use Videdal.DatabaseCase, async: true

  import Hawk.TestConn, only: [conn: 1, resp: 1]

  alias Hawk.Authority
  alias Hawk.JsonApi.Controller
  alias Hawk.WriterCheckOrderTest.{Courses, Writer}

  setup do
    course = insert(:course, title: "Math")
    teacher = insert(:teacher, school_id: course.school_id)
    attrs = %{title: "Math", school_id: course.school_id, teacher_id: teacher.id}
    admin = Authority.new(:school_admin, 1, scopes: %{school_id: course.school_id})
    outsider = Authority.new(:school_admin, 2, scopes: %{school_id: insert(:school).id})
    {:ok, course: course, attrs: attrs, admin: admin, outsider: outsider}
  end

  test "a denied caller learns nothing from validators", %{course: course, attrs: attrs, outsider: outsider} do
    other = insert(:course, school_id: course.school_id)

    assert {:not_authorized, _} = Writer.create(attrs, outsider)
    assert {:not_authorized, _} = Writer.update(other, %{title: "Math"}, outsider)

    for changeset <- [Writer.change_create(attrs, outsider), Writer.change_update(other, %{title: "Math"}, outsider)] do
      assert [base: {_message, [validation: :authorization]}] = changeset.errors
    end

    refute_received :validator_ran
  end

  test "validators do not run on a reference the caller cannot see", %{attrs: attrs, admin: admin} do
    assert {:not_authorized, _} = Writer.create(%{attrs | teacher_id: insert(:teacher).id}, admin)
    refute_received :validator_ran
  end

  test "an allowed caller still gets validation errors", %{attrs: attrs, admin: admin} do
    assert {:invalid, context} = Writer.create(attrs, admin)
    assert context.changeset.errors[:title]
  end

  test "a missing required field is reported as such, not as a denial", %{attrs: attrs, admin: admin} do
    assert {:invalid, context} = Writer.create(Map.delete(attrs, :school_id), admin)
    assert context.changeset.errors[:school_id]
    refute_received :validator_ran
  end

  test "values a validator sets are authorized too", %{attrs: attrs, admin: admin} do
    Process.put(:move_to_school, insert(:school).id)
    assert {:not_authorized, _} = Writer.create(%{attrs | title: "Art"}, admin)
  end

  test "JSON:API reports an error on several fields as a validation error", %{attrs: attrs, admin: admin} do
    params = %{
      "data" => %{
        "type" => "courses",
        "attributes" => %{"title" => attrs.title},
        "relationships" => %{
          "school" => %{"data" => %{"type" => "schools", "id" => attrs.school_id}},
          "teacher" => %{"data" => %{"type" => "teachers", "id" => attrs.teacher_id}}
        }
      }
    }

    conn = Controller.create(conn(admin), Courses, Videdal.Course, params)
    assert conn.status == 422
    assert [%{detail: "has already been taken", source: %{pointer: "/data/attributes/title"}}] = resp(conn).errors
  end
end
