defmodule Hawk.JsonApiRelationshipEndpointTest.Controller do
  use Hawk.JsonApi.Controller,
    resource: Videdal.Courses
end

defmodule Hawk.JsonApiRelationshipEndpointTest do
  # Query-count assertions attach a global Repo telemetry handler, so concurrent
  # database tests would make the count nondeterministic.
  use Videdal.DatabaseCase, async: false

  import Hawk.TestConn, only: [conn: 1, resp: 1]

  alias Hawk.Authority
  alias Hawk.JsonApiRelationshipEndpointTest.Controller

  test "both relationship endpoints reject cursor pagination" do
    course = insert(:course)
    grade = insert(:grade, course_id: course.id)
    cursor = Hawk.Reader.Cursor.encode([asc: :id], grade)

    for endpoint <- [:relationship, :related], after_cursor <- [cursor, "invalid"] do
      response =
        apply(Controller, endpoint, [
          conn(Authority.system()),
          %{"id" => course.id, "relationship" => "grades", "page" => %{"size" => "1", "after" => after_cursor}}
        ])

      assert response.status == 400
      assert [%{code: "bad_request", detail: detail}] = resp(response).errors
      assert detail =~ "page[after]"
      assert detail =~ "page[number]"
    end
  end

  test "both relationship endpoints still advance numbered pages" do
    course = insert(:course)
    grades = for _ <- 1..2, do: insert(:grade, course_id: course.id)
    [first, second] = Enum.sort_by(grades, & &1.id)

    for endpoint <- [:relationship, :related], {number, expected} <- [{1, first}, {2, second}] do
      response =
        apply(Controller, endpoint, [
          conn(Authority.system()),
          %{"id" => course.id, "relationship" => "grades", "page" => %{"size" => "1", "number" => number}}
        ])

      assert response.status == 200
      assert [%{id: id}] = resp(response).data
      assert id == expected.id
    end
  end

  test "show documents include self links for resources and relationships" do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id)
    course = insert(:course, school_id: school.id, teacher_id: teacher.id, title: "Math")

    conn = Controller.show(conn(Authority.system()), %{"id" => course.id})

    assert conn.status == 200
    body = resp(conn)
    assert body.links.self == "/courses/#{course.id}"
    assert body.data.links.self == "/courses/#{course.id}"

    assert body.data.relationships.teacher.links.self ==
             "/courses/#{course.id}/relationships/teacher"

    assert body.data.relationships.teacher.links.related ==
             "/courses/#{course.id}/teacher"
  end

  test "relationship endpoint returns relationship linkage" do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id)
    course = insert(:course, school_id: school.id, teacher_id: teacher.id, title: "Math")

    conn =
      Controller.relationship(conn(Authority.system()), %{
        "id" => course.id,
        "relationship" => "teacher"
      })

    assert conn.status == 200

    assert resp(conn) == %{
             links: %{
               self: "/courses/#{course.id}/relationships/teacher",
               related: "/courses/#{course.id}/teacher"
             },
             data: %{type: "teachers", id: teacher.id}
           }
  end

  test "related endpoint returns the related resource document" do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id, name: "Ada")
    course = insert(:course, school_id: school.id, teacher_id: teacher.id, title: "Math")

    conn =
      Controller.related(conn(Authority.system()), %{
        "id" => course.id,
        "relationship" => "teacher"
      })

    assert conn.status == 200
    body = resp(conn)
    assert body.links.self == "/teachers/#{teacher.id}"
    assert body.data.type == "teachers"
    assert body.data.id == teacher.id
  end

  test "related endpoint returns collections for to-many relationships" do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id)
    student = insert(:student, school_id: school.id)
    course = insert(:course, school_id: school.id, teacher_id: teacher.id, title: "Math")

    grade =
      insert(:grade,
        school_id: school.id,
        student_id: student.id,
        course_id: course.id,
        score: 12
      )

    conn =
      Controller.related(conn(Authority.system()), %{
        "id" => course.id,
        "relationship" => "grades"
      })

    assert conn.status == 200
    body = resp(conn)
    assert body.links.self == "/grades"
    assert [grade_doc] = body.data
    assert grade_doc.type == "grades"
    assert grade_doc.id == grade.id
  end

  test "both endpoints hide inaccessible parents for to-one and to-many relationships" do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id)
    course = insert(:course, school_id: school.id, teacher_id: teacher.id)
    other_school = insert(:school)
    authority = Authority.new(:school_admin, Ecto.UUID.generate(), scopes: %{school_id: other_school.id})

    for endpoint <- [:relationship, :related], relationship <- ["teacher", "grades"] do
      response = apply(Controller, endpoint, [conn(authority), %{"id" => course.id, "relationship" => relationship}])

      assert response.status == 404

      assert resp(response) == %{
               errors: [%{status: "404", code: "not_found", title: "Not found", detail: "course was not found"}]
             }
    end
  end

  test "both to-many endpoints scope linkage, resources, and totals through the related policy" do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id)
    course = insert(:course, school_id: school.id, teacher_id: teacher.id)
    student = insert(:student, school_id: school.id)
    other_student = insert(:student, school_id: school.id)
    visible = insert(:grade, school_id: school.id, course_id: course.id, student_id: student.id)
    insert(:grade, school_id: school.id, course_id: course.id, student_id: other_student.id)
    authority = Authority.new(:student, student.id, scopes: %{school_id: school.id, student_id: student.id})

    for endpoint <- [:relationship, :related] do
      response =
        apply(Controller, endpoint, [
          conn(authority),
          %{"id" => course.id, "relationship" => "grades", "page" => %{"size" => "1", "total" => "true"}}
        ])

      assert response.status == 200
      assert [%{id: id, type: "grades"}] = resp(response).data
      assert id == visible.id
      assert resp(response).meta.page == %{size: 1, number: 1, count: 1, total_count: 1}
    end
  end

  test "relationship endpoints return not found for unknown relationships" do
    hostile = "hawk_hostile_relationship_#{System.unique_integer([:positive])}"
    course_id = Videdal.course_id()

    {relationship_conn, relationship_queries} =
      count_queries(fn ->
        Controller.relationship(conn(Authority.system()), %{
          "id" => course_id,
          "relationship" => hostile
        })
      end)

    {related_conn, related_queries} =
      count_queries(fn ->
        Controller.related(conn(Authority.system()), %{
          "id" => course_id,
          "relationship" => hostile
        })
      end)

    expected_error = %{
      status: "404",
      code: "not_found",
      title: "Not found",
      detail: "relationship #{inspect(hostile)} was not found"
    }

    assert relationship_conn.status == 404
    assert related_conn.status == 404

    assert %{errors: [^expected_error]} = resp(relationship_conn)
    assert %{errors: [^expected_error]} = resp(related_conn)
    assert relationship_queries == 0
    assert related_queries == 0
    assert_raise ArgumentError, fn -> String.to_existing_atom(hostile) end
  end
end
