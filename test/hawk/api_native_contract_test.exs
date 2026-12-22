defmodule Hawk.ApiNativeContractTest.InternalSchoolFilters do
  @moduledoc false

  use Hawk.Reader.FilterSet, schema: Videdal.School

  filter(:name, internal: true)

  filter :named_like, internal: true do
    fn {:eq, fragment} -> dynamic([root: school], ilike(school.name, ^"%#{fragment}%")) end
  end
end

defmodule Hawk.ApiNativeContractTest.Reader do
  @moduledoc false

  use Hawk.Reader.Resource,
    repo: Videdal.Repo,
    schema: Videdal.School,
    policy: Videdal.Schools.Policy

  import_filters(Hawk.ApiNativeContractTest.InternalSchoolFilters)

  filter(:id)

  filter :equality_only do
    fn {:eq, flag} when is_boolean(flag) -> if flag, do: :all, else: :none end
  end

  filter :delegating do
    fn {:eq, value} -> delegate(value) end
  end

  defp delegate(:known), do: :all
end

defmodule Hawk.ApiNativeContractTest.CoursesController do
  use Hawk.JsonApi.Controller, resource: Videdal.Courses
end

defmodule Hawk.ApiNativeContractTest do
  use Videdal.DatabaseCase, async: true

  import Hawk.TestConn, only: [conn: 1, resp: 1]

  alias Hawk.{Authority, Errors, MutationContext}
  alias Hawk.ApiNativeContractTest.{InternalSchoolFilters, Reader}
  alias Hawk.JsonApi.Request
  alias Hawk.ApiNativeContractTest.CoursesController

  describe "internal filters" do
    test "are declared but kept out of the public filter keys" do
      assert InternalSchoolFilters.__hawk_filter_set__().internal_filter_keys == MapSet.new([:name, :named_like])
      assert Reader.internal_filter_keys() == MapSet.new([:name, :named_like])
      assert Reader.public_filter_keys() == MapSet.new([:id, :equality_only, :delegating])
      assert MapSet.subset?(Reader.internal_filter_keys(), Reader.filter_keys())
    end

    test "still filter for server code" do
      school = insert(:school)
      teacher = insert(:teacher, school_id: school.id)
      other_teacher = insert(:teacher, school_id: school.id)
      course = insert(:course, school_id: school.id, teacher_id: teacher.id, waitlist_count: 4)
      insert(:course, school_id: school.id, teacher_id: other_teacher.id, waitlist_count: 0)

      assert [%{id: id}] = Videdal.Courses.Reader.all(authority: Authority.system(), filter: %{taught_by: teacher.id})
      assert id == course.id

      assert [%{id: ^id}] =
               Videdal.Courses.Reader.all(authority: Authority.system(), filter: %{waitlist_count: {:gt, 0}})

      insert(:school, name: "Northfield")
      assert [%{name: "Northfield"}] = Reader.all(authority: Authority.system(), filter: %{named_like: "north"})
    end

    test "are unknown filter keys to HTTP clients" do
      for key <- ["taught_by", "waitlist_count"] do
        assert_raise Hawk.InputError, ~r/unknown filter key "#{key}"/, fn ->
          Request.request_options(%{"filter" => %{key => "1"}}, reader: Videdal.Courses.Reader)
        end
      end

      school = insert(:school)
      conn = CoursesController.index(conn(school_admin(school)), %{"filter" => %{"taught_by" => Ecto.UUID.generate()}})

      assert conn.status == 400
      assert [%{detail: ~s(unknown filter key "taught_by")}] = resp(conn).errors
    end

    test "are left out of OpenAPI and the plans spec" do
      spec = Hawk.OpenApi.spec([Videdal.Courses], title: "Test API")
      filter = Enum.find(spec.paths["/courses"].get.parameters, &(Map.get(&1, :name) == "filter"))

      refute filter.description =~ "taught_by"
      refute filter.description =~ "waitlist_count"

      read = Enum.find(Hawk.Plans.Spec.spec([Videdal.Courses]).resources["courses"].ops, &(&1.op == :read))
      refute :taught_by in read.filters
      refute :waitlist_count in read.filters
    end
  end

  describe "custom filter operators" do
    test "an operator the handler does not match is a client error" do
      assert_raise Hawk.InputError,
                   ~s(filter "equality_only" does not support operator :neq with the given value),
                   fn ->
                     Reader.all(authority: Authority.system(), filter: %{equality_only: {:neq, true}})
                   end

      assert_raise Hawk.InputError, ~r/filter "equality_only" does not support operator :eq/, fn ->
        Reader.all(authority: Authority.system(), filter: %{equality_only: "yes"})
      end
    end

    test "the controller answers an unsupported operator with 400" do
      school = insert(:school)

      conn =
        CoursesController.index(conn(school_admin(school)), %{
          "filter" => %{"similar_to_course_id" => %{"neq" => Ecto.UUID.generate()}}
        })

      assert conn.status == 400

      assert [%{detail: ~s(filter "similar_to_course_id" does not support operator :neq with the given value)}] =
               resp(conn).errors
    end

    test "a clause error deeper in application code is not masked" do
      assert_raise FunctionClauseError, ~r/delegate\/1/, fn ->
        Reader.all(authority: Authority.system(), filter: %{delegating: :unknown})
      end
    end
  end

  describe "action params" do
    test "param errors point at the action meta member" do
      school = insert(:school)
      course = insert(:course, school_id: school.id, teacher_id: insert(:teacher, school_id: school.id).id)

      conn =
        CoursesController.hawk_action(conn(school_admin(school)), %{
          "id" => course.id,
          "action" => "label",
          "meta" => %{"labels" => ["core", "honours"]}
        })

      assert conn.status == 422

      assert [%{source: %{pointer: "/meta/labels"}, detail: "contains an unknown label"}] = resp(conn).errors
    end

    test "param errors keep their key in LiveView error maps" do
      context =
        %Videdal.Course{}
        |> MutationContext.update(%{}, Authority.system())
        |> MutationContext.add_param_error(:labels, "has %{count} too many", count: 1)

      assert Errors.to_live_view({:invalid, context}) == {:error, %{labels: ["has 1 too many"]}}
    end

    test "param schema keywords reach the OpenAPI request body" do
      spec = Hawk.OpenApi.spec([Videdal.Courses], title: "Test API")
      action = spec.paths["/courses/{id}/-actions/label"].post
      labels = action.requestBody.content["application/vnd.api+json"].schema.properties.meta.properties.labels

      assert labels == %{
               type: "array",
               items: %{type: "string", enum: ["core", "elective", "lab"]},
               maxItems: 2,
               description: "Curriculum labels, at most two."
             }
    end

    test "the plans spec carries the param schema and stays JSON-encodable" do
      label =
        Hawk.Plans.Spec.spec([Videdal.Courses]).resources["courses"].ops
        |> Enum.find(&(&1.op == :action and &1.name == "label"))

      assert label.params.labels.type == %{array: :string}
      assert label.params.labels.schema.maxItems == 2
      assert Jason.encode!(label)
    end

    test "a non-map param schema is rejected at compile time" do
      assert_raise ArgumentError, ~r/action param :schema must be a map/, fn ->
        Code.compile_string("""
        defmodule Hawk.ApiNativeContractTest.BadSchemaActions do
          use Hawk.Actions
          action("bad", params: [tag: [type: :string, schema: [enum: ["a"]]]])
          def bad(model, _params, _authority), do: {:ok, model}
        end
        """)
      end
    end
  end

  defp school_admin(school) do
    Authority.new(:school_admin, Videdal.school_admin_id(), scopes: %{school_id: school.id})
  end
end
