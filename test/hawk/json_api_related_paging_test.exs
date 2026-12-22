defmodule Hawk.JsonApiRelatedPagingTest.GradesReader do
  use Hawk.Reader.Resource, repo: Videdal.Repo, schema: Videdal.Grade, policy: Videdal.Grades.Policy

  filter(:id)
  filter(:school_id)
  sort(:score)
end

defmodule Hawk.JsonApiRelatedPagingTest.CoursesReader do
  use Hawk.Reader.Resource, repo: Videdal.Repo, schema: Videdal.Course, policy: Videdal.Courses.Policy

  filter(:id)
  filter(:school_id)
  preload(:grades, reader: Hawk.JsonApiRelatedPagingTest.GradesReader)
end

defmodule Hawk.JsonApiRelatedPagingTest do
  use Videdal.DatabaseCase, async: true

  import Hawk.TestConn, only: [conn: 1, resp: 1]

  alias Hawk.Authority
  alias Hawk.JsonApi.Controller
  alias Hawk.JsonApiRelatedPagingTest.CoursesReader

  test "pages of rows with equal sort values are ordered by identity" do
    course = insert(:course)
    ids = for _ <- 1..4, do: Ecto.UUID.generate()
    for id <- Enum.sort(ids, :desc), do: insert(:grade, id: id, course_id: course.id, score: 7)

    for endpoint <- [:related, :relationship], {sort, direction} <- [{"score", :asc}, {"-score", :desc}] do
      seen =
        for number <- 1..4 do
          conn =
            apply(Controller, endpoint, [
              conn(Authority.system()),
              Videdal.Courses,
              Videdal.Course,
              CoursesReader,
              %{
                "id" => course.id,
                "relationship" => "grades",
                "sort" => sort,
                "page" => %{"size" => "1", "number" => to_string(number), "total" => "true"}
              }
            ])

          assert conn.status == 200
          assert %{size: 1, number: ^number, count: 1, total_count: 4} = resp(conn).meta.page
          assert [%{id: id}] = resp(conn).data
          id
        end

      assert {endpoint, sort, seen} == {endpoint, sort, Enum.sort(ids, direction)}
    end
  end
end
