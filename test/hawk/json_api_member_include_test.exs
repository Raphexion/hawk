defmodule Hawk.JsonApiMemberIncludeTest.Controller do
  use Hawk.JsonApi.Controller, resource: Videdal.Courses
end

defmodule Hawk.JsonApiMemberIncludeTest do
  use Videdal.DatabaseCase, async: true

  import Hawk.TestConn, only: [conn: 1, resp: 1]

  alias Hawk.Authority
  alias Hawk.JsonApiMemberIncludeTest.Controller

  for id_kind <- [:uuid, :short_id] do
    test "#{id_kind} member includes honor nested reader policies and sparse fieldsets" do
      course = insert(:course)
      student = insert(:student, school_id: course.school_id)
      visible = insert(:grade, course_id: course.id, school_id: course.school_id, student_id: student.id)
      insert(:grade, course_id: course.id, school_id: course.school_id)
      authority = Authority.new(:student, student.id, scopes: %{school_id: course.school_id, student_id: student.id})
      id = member_id(course.id, unquote(id_kind))

      response =
        Controller.show(conn(authority), %{
          "id" => id,
          "include" => "teacher,grades.student",
          "fields" => %{"courses" => "title,teacher,grades", "teachers" => "name", "students" => "name"}
        })

      assert response.status == 200
      body = resp(response)
      assert body.data.attributes == %{title: course.title}
      assert body.data.relationships.grades.data == [%{type: "grades", id: visible.id}]
      assert included_ids(body) == Enum.sort([visible.id, student.id])
      included_student = Enum.find(body.included, &(&1.type == "students"))
      assert included_student.attributes == %{name: student.name}
      assert included_student.relationships == %{}
    end

    test "#{id_kind} member can include a relationship omitted from its sparse fieldset" do
      course = insert(:course)

      response =
        Controller.show(conn(Authority.system()), %{
          "id" => member_id(course.id, unquote(id_kind)),
          "include" => "teacher",
          "fields" => %{"courses" => "title", "teachers" => "name"}
        })

      assert response.status == 200
      body = resp(response)
      assert body.data.relationships == %{}
      assert [%{type: "teachers", id: id, relationships: %{}}] = body.included
      assert id == course.teacher_id
    end

    test "#{id_kind} member rejects unknown and hidden includes" do
      course = insert(:course)

      for include <- ["grades.secret", "enrollments"] do
        response =
          Controller.show(conn(Authority.public()), %{
            "id" => member_id(course.id, unquote(id_kind)),
            "include" => include
          })

        assert response.status == 400
        assert [%{code: "bad_request", detail: detail}] = resp(response).errors
        assert detail =~ "unknown include"
      end
    end
  end

  test "index can include a relationship omitted from its sparse fieldset" do
    course = insert(:course)

    response =
      Controller.index(conn(Authority.system()), %{
        "include" => "teacher",
        "fields" => %{"courses" => "title", "teachers" => "name"}
      })

    assert response.status == 200
    body = resp(response)
    assert [%{id: course_id, relationships: %{}}] = body.data
    assert course_id == course.id
    assert [%{type: "teachers", id: teacher_id}] = body.included
    assert teacher_id == course.teacher_id
  end

  test "related endpoint loads a to-one relationship omitted from the parent's sparse fieldset" do
    course = insert(:course)

    response =
      Controller.related(conn(Authority.system()), %{
        "id" => course.id,
        "relationship" => "teacher",
        "fields" => %{"courses" => "title"}
      })

    assert response.status == 200
    assert %{type: "teachers", id: teacher_id} = resp(response).data
    assert teacher_id == course.teacher_id
  end

  defp member_id(id, :uuid), do: id
  defp member_id(id, :short_id), do: String.slice(id, 0, 8)
  defp included_ids(body), do: body.included |> Enum.map(& &1.id) |> Enum.sort()
end
