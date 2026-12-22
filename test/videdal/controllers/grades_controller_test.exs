defmodule Videdal.Controllers.GradesControllerTest.GradesController do
  use Hawk.JsonApi.Controller, resource: Videdal.Grades
end

defmodule Videdal.Controllers.GradesControllerTest do
  use Videdal.DatabaseCase, async: true

  import Hawk.TestConn, only: [conn: 1, resp: 1]

  alias Hawk.Authority
  alias Videdal.Controllers.GradesControllerTest.GradesController

  setup do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id)
    student = insert(:student, school_id: school.id)
    course = insert(:course, school_id: school.id, teacher_id: teacher.id)
    authority = Authority.new(:teacher, teacher.id, scopes: %{school_id: school.id, teacher_id: teacher.id})

    {:ok, school: school, student: student, course: course, authority: authority}
  end

  test "a teacher grades a student in their own course", context do
    conn = create(context.authority, context.school, context.student, context.course)

    assert conn.status == 201
    assert resp(conn).data.attributes == %{score: 12}
    assert [%{score: 12, school_id: school_id}] = Repo.all(Videdal.Grade)
    assert school_id == context.school.id
  end

  test "grades cannot point at records outside the teacher's reach", context do
    colleagues = insert(:course, school_id: context.school.id)

    for {student, course} <- [{insert(:student), context.course}, {context.student, colleagues}] do
      assert create(context.authority, context.school, student, course).status == 403
    end

    # A school admin may grade any course in the school, but only its own students.
    admin = Authority.new(:school_admin, 1, scopes: %{school_id: context.school.id})
    assert create(admin, context.school, insert(:student), context.course).status == 403
    assert create(admin, context.school, context.student, insert(:course)).status == 403
    assert Repo.all(Videdal.Grade) == []
  end

  defp create(authority, school, student, course) do
    GradesController.create(conn(authority), %{
      "data" => %{
        "type" => "grades",
        "attributes" => %{"score" => 12},
        "relationships" => %{
          "school" => %{"data" => %{"type" => "schools", "id" => school.id}},
          "student" => %{"data" => %{"type" => "students", "id" => student.id}},
          "course" => %{"data" => %{"type" => "courses", "id" => course.id}}
        }
      }
    })
  end
end
