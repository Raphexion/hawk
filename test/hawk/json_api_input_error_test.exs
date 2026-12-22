defmodule Hawk.JsonApiInputErrorTest.BuggyCourses do
  # A resource whose domain code has a bug.
  def __hawk_resource__(key), do: Videdal.Courses.__hawk_resource__(key)
  def one(opts), do: Videdal.Courses.one(opts)
  def create(_attrs, _authority), do: raise(ArgumentError, "secret internal detail")
  def delete(_course, _authority), do: Videdal.Repo.get(Videdal.Course, "not-a-uuid")
end

defmodule Hawk.JsonApiInputErrorTest do
  use Videdal.DatabaseCase, async: true

  import Hawk.TestConn, only: [conn: 1, resp: 1]

  alias Hawk.Authority
  alias Hawk.JsonApi.Controller
  alias Hawk.JsonApiInputErrorTest.BuggyCourses
  alias Videdal.Course

  test "a bug in host code is not reported as a client mistake" do
    params = %{"data" => %{"type" => "courses", "attributes" => %{"title" => "Math"}}}
    system = conn(Authority.system())

    assert_raise ArgumentError, "secret internal detail", fn ->
      Controller.create(system, BuggyCourses, Course, params)
    end

    assert_raise Ecto.Query.CastError, fn ->
      Controller.delete(system, BuggyCourses, Course, %{"id" => insert(:course).id})
    end
  end

  test "text that reads like a boolean can be searched for" do
    insert(:course, title: "true")
    params = %{"filter" => %{"title" => %{"like" => "true"}}}
    conn = Controller.index(conn(Authority.system()), Videdal.Courses, Course, Videdal.Courses.Reader, params)
    assert [%{attributes: %{title: "true"}}] = resp(conn).data
  end

  test "invalid values are client mistakes, including those a custom filter rejects" do
    for {resource, params} <- [
          {Videdal.Grades, %{"filter" => %{"score_range" => %{"minimum" => "low", "maximum" => "9"}}}},
          {Videdal.Grades, %{"filter" => %{"score" => "high"}}},
          {Videdal.Grades, %{"filter" => %{"student_name" => %{"gt" => "A"}}}},
          {Videdal.Courses, %{"page" => %{"size" => "many"}}},
          {Videdal.Courses, %{"page" => %{"size" => "0"}}},
          {Videdal.Courses, %{"page" => %{"size" => "100000"}}},
          {Videdal.Courses, %{"page" => %{"number" => "0"}}},
          {Videdal.Courses, %{"page" => %{"number" => "1", "after" => "x"}}},
          {Videdal.Courses, %{"page" => %{"after" => "x"}}}
        ] do
      conn =
        Controller.index(
          conn(Authority.system()),
          resource,
          resource.__hawk_resource__(:model),
          resource.__hawk_resource__(:reader),
          params
        )

      assert {params, conn.status} == {params, 400}
      assert [%{code: "bad_request"}] = resp(conn).errors
    end
  end
end
