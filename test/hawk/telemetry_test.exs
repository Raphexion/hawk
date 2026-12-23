defmodule Hawk.TelemetryTest.CoursesController do
  use Hawk.JsonApi.Controller, resource: Videdal.Courses
end

defmodule Hawk.TelemetryTest.Crashing do
  def __hawk_resource__(key), do: Videdal.Courses.__hawk_resource__(key)
  def create(attrs, _authority), do: Map.fetch!(%{attrs => 1}, :missing)
end

defmodule Hawk.TelemetryTest.Secret do
  use Hawk.Model, hide_from_traces: [:id, :school_id]

  model "secrets" do
    belongs_to(:school, Videdal.School)
    belongs_to(:teacher, Videdal.Teacher)
  end
end

defmodule Hawk.TelemetryTest.Redacted do
  use Ecto.Schema

  # Protocols are already consolidated when tests compile.
  @derive_inspect_for_redacted_fields false
  @primary_key {:id, :binary_id, redact: true}
  schema("redacted", do: field(:name, :string))
end

defmodule Hawk.TelemetryTest.Plain do
  use Ecto.Schema

  schema("plain", do: field(:name, :string))
end

defmodule Hawk.TelemetryTest.Pointer do
  use Hawk.Model

  model "pointers" do
    belongs_to(:secret, Hawk.TelemetryTest.Secret)
    belongs_to(:redacted, Hawk.TelemetryTest.Redacted)
    belongs_to(:plain, Hawk.TelemetryTest.Plain, type: :id)
  end
end

defmodule Hawk.TelemetryTest do
  # One test changes application config.
  use Videdal.DatabaseCase, async: false

  import Hawk.TestConn, only: [conn: 1]
  import Hawk.TestTelemetry, only: [record: 1, phase: 2]

  alias Hawk.{Authority, Plan, Plans}
  alias Hawk.TelemetryTest.{CoursesController, Crashing}
  alias Videdal.{Course, Courses, Grades}

  setup do
    course = insert(:course, title: "Math")
    admin = Authority.new(:school_admin, "admin-1", scopes: %{school_id: course.school_id})
    outsider = Authority.new(:school_admin, "admin-2", scopes: %{school_id: insert(:school).id})
    {:ok, course: course, admin: admin, outsider: outsider}
  end

  describe "reads" do
    test "report the operation, role, field names and row count", %{course: course, admin: admin} do
      insert(:course, school_id: course.school_id, title: "Art")

      {_page, events} =
        record(fn -> Courses.page(authority: admin, filter: %{school_id: course.school_id}, preloads: [:teacher]) end)

      assert [{[:hawk, :read, :start], start, _}, {[:hawk, :read, :stop], stop, metadata}] = events
      assert is_integer(start.system_time)
      assert is_integer(stop.duration)
      assert stop.count == 2

      assert %{
               reader: Courses.Reader,
               model: Course,
               operation: :page,
               role: :school_admin,
               filters: [:school_id],
               includes: [:teacher],
               result: :ok
             } = metadata
    end

    test "report one result per call", %{course: course, admin: admin, outsider: outsider} do
      for {fun, expected} <- [
            {fn -> Courses.one(authority: admin, filter: %{id: course.id}) end, {:one, :ok, 1}},
            {fn -> Courses.one(authority: outsider, filter: %{id: course.id}) end, {:one, :not_found, 0}},
            {fn -> Courses.all(authority: admin) end, {:all, :ok, 1}},
            {fn -> Courses.count(authority: admin) end, {:count, :ok, 1}},
            # The total may need a second query, but it is still one read.
            {fn -> Courses.page(authority: admin, page: %{size: 1, number: 9, total: true}) end, {:page, :ok, 0}}
          ] do
        {_result, events} = record(fun)

        assert [{[:hawk, :read, :start], _, _}, {[:hawk, :read, :stop], %{count: count}, metadata}] = events
        assert {metadata.operation, metadata.result, count} == expected
      end
    end
  end

  describe "writes" do
    test "report one result, and why a write was denied", %{course: course, admin: admin, outsider: outsider} do
      teacher = insert(:teacher, school_id: course.school_id)
      foreign = insert(:teacher)
      attrs = %{title: "Art", school_id: course.school_id, teacher_id: teacher.id}

      for {fun, expected} <- [
            {fn -> Courses.create(attrs, admin) end, %{operation: :create, result: :ok}},
            {fn -> Courses.create(%{attrs | title: nil}, admin) end,
             %{operation: :create, result: :invalid, invalid: [:title]}},
            {fn -> Courses.create(attrs, outsider) end,
             %{operation: :create, result: :not_authorized, denied_by: :policy}},
            {fn -> Courses.create(%{attrs | teacher_id: foreign.id}, admin) end,
             %{operation: :create, result: :not_authorized, denied_by: :relationships}},
            {fn -> Courses.update(course, %{title: "Algebra"}, admin) end, %{operation: :update, result: :ok}},
            {fn -> Courses.delete(course, outsider) end,
             %{operation: :delete, result: :not_authorized, denied_by: :policy}},
            {fn -> Courses.delete(course, admin) end, %{operation: :delete, result: :ok}}
          ] do
        {_result, events} = record(fun)

        assert [{[:hawk, :write, :start], _, _}, {[:hawk, :write, :stop], _, metadata}] = events
        base = %{resource: Courses, model: Course, role: :school_admin}

        assert Map.take(metadata, [:operation, :result, :denied_by, :invalid | Map.keys(base)]) ==
                 Map.merge(base, expected)
      end
    end
  end

  describe "actions" do
    test "report the declared action and its result", %{course: course, admin: admin} do
      params = %{"seat_count" => 2, "waitlist_count" => 1}

      for {name, params, expected} <- [
            {"open-registration", params, %{action: "open-registration", result: :ok}},
            {"open-registration", %{params | "seat_count" => "many"},
             %{action: "open-registration", result: :invalid, invalid: [:seat_count]}},
            # The name comes from the client, so an undeclared one is not repeated.
            {"secret-name", %{}, %{action: nil, result: :not_found}}
          ] do
        {_result, events} = record(fn -> Courses.action(name, course, params, admin) end)
        assert [{:action, metadata}] = events |> phase(:stop) |> Enum.filter(&match?({:action, _}, &1))
        assert Map.take(metadata, [:action, :result, :invalid]) == expected
        assert metadata.resource == Courses
      end
    end

    test "report the failed step of a two-phase action" do
      grade = insert(:grade)
      multi_error = {:error, :grade, {:not_authorized, Hawk.MutationContext.delete(grade, Authority.public())}, %{}}
      assert %{result: :not_authorized} = Hawk.Telemetry.outcome(multi_error)
      assert %{result: :error} = Hawk.Telemetry.outcome({:error, :notify, :timeout, %{}})
      # Handwritten writers may return less than Hawk's own.
      assert %{result: :not_authorized} = Hawk.Telemetry.outcome({:not_authorized, "no"})
      assert %{result: :invalid} = Hawk.Telemetry.outcome({:invalid, %{}})
    end
  end

  describe "plans" do
    test "report previews and runs around the writes they make", %{course: course} do
      plan = Plan.new([%{op: :update, resource: "courses", id: course.id, attrs: %{title: "Science"}}])
      system = Authority.system()

      {{:ok, %{fingerprint: fingerprint}}, events} = record(fn -> Plans.preview(plan, system) end)

      assert {:plan, %{operation: :preview, result: :ok, steps: 1, role: :system}} =
               events |> phase(:stop) |> List.last()

      assert {:plan, _} = events |> phase(:start) |> hd()
      assert Enum.any?(phase(events, :stop), &match?({:write, %{operation: :update}}, &1))

      Repo.update!(Ecto.Changeset.change(course, title: "Changed"))
      {_result, events} = record(fn -> Plans.run(plan, system, fingerprint) end)
      assert {:plan, %{operation: :run, result: :conflict}} = events |> phase(:stop) |> List.last()

      {_result, events} = record(fn -> Plans.run(Plan.new([]), system, fingerprint) end)
      assert [{:plan, %{operation: :run, result: :invalid, steps: 0}}] = phase(events, :stop)
    end
  end

  describe "JSON:API requests" do
    test "report status and result around the reads and writes they make", %{course: course, admin: admin} do
      {conn, events} = record(fn -> CoursesController.delete(conn(admin), %{"id" => course.id}) end)

      assert conn.status == 204
      assert [{:request, _}, {:read, _}, {:write, _}] = phase(events, :start)

      assert [{:read, _}, {:write, _}, {:request, metadata}] = phase(events, :stop)

      assert %{resource: Courses, model: Course, operation: :delete, role: :school_admin, status: 204, result: :ok} =
               metadata
    end

    test "report exactly one result for every outcome", %{course: course, admin: admin, outsider: outsider} do
      student = Authority.new(:student, "s", scopes: %{school_id: course.school_id, student_id: Ecto.UUID.generate()})
      anonymous = Plug.Test.conn("get", "/")

      update = %{
        "id" => course.id,
        "data" => %{"type" => "courses", "id" => course.id, "attributes" => %{"title" => ""}}
      }

      grades = %{"id" => course.id, "relationship" => "grades"}

      for {action, conn, params, expected} <- [
            {:index, conn(admin), %{}, {:index, 200, :ok}},
            {:show, conn(admin), %{"id" => course.id}, {:show, 200, :ok}},
            {:show, conn(outsider), %{"id" => course.id}, {:show, 404, :not_found}},
            {:show, conn(admin), %{"id" => course.id, "include" => "secret"}, {:show, 400, :invalid}},
            {:index, anonymous, %{}, {:index, 401, :unauthenticated}},
            {:update, conn(admin), update, {:update, 422, :invalid}},
            {:related, conn(admin), grades, {:related, 200, :ok}},
            {:relationship, conn(admin), grades, {:relationship, 200, :ok}},
            {:hawk_action, conn(admin), %{"id" => course.id, "action" => "secret", "meta" => %{}},
             {:action, 404, :not_found}},
            {:create, conn(student), create_params(course), {:create, 403, :not_authorized}}
          ] do
        {_conn, events} = record(fn -> apply(CoursesController, action, [conn, params]) end)
        assert [{:request, metadata}] = events |> phase(:stop) |> Enum.filter(&match?({:request, _}, &1))
        assert {metadata.operation, metadata.status, metadata.result} == expected
      end
    end

    test "report a visitor's role on a public endpoint" do
      {_conn, events} =
        record(fn ->
          Hawk.JsonApi.Controller.index(Plug.Test.conn("get", "/"), Courses, Course, Courses.Reader, %{}, true)
        end)

      assert {:request, %{role: :public}} = events |> phase(:stop) |> List.last()
    end
  end

  test "a crash is reported without the values it carries, and still propagates", %{course: course, admin: admin} do
    {_result, events} =
      record(fn ->
        assert_raise KeyError, fn ->
          Hawk.JsonApi.Controller.create(conn(admin), Crashing, Course, create_params(course, "secret-title"))
        end
      end)

    assert [{:request, metadata}] = phase(events, :exception)
    assert %{kind: :error, exception: KeyError, stacktrace: [_ | _]} = metadata
    refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ "secret-title"
    assert Enum.all?(metadata.stacktrace, fn {_module, _function, arity, _location} -> is_integer(arity) end)
  end

  test "events carry no values besides record ids", %{course: course} do
    authority =
      Authority.new(:school_admin, "secret-identity", scopes: %{school_id: course.school_id, api_key: "secret-key"})

    {_result, events} =
      record(fn ->
        CoursesController.index(conn(authority), %{"filter" => %{"title" => "secret-title"}})
        CoursesController.index(conn(authority), %{"filter" => %{"secret-key" => "1"}})
        CoursesController.show(conn(authority), %{"id" => "secret-id"})
        CoursesController.create(conn(authority), create_params(course, "secret-title"))
        Courses.update(course, %{title: "secret-title"}, authority)
        Grades.create(%{score: "secret-score"}, authority)
        Courses.action("label", course, %{"labels" => ["secret-label"]}, authority)
      end)

    assert length(events) > 10
    refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ "secret"
  end

  describe "ids" do
    test "name the record, what it points at, and the caller", %{course: course} do
      user_id = Ecto.UUID.generate()
      admin = Authority.new(:school_admin, user_id, scopes: %{school_id: course.school_id, level: 3})
      course_ids = %{id: course.id, school_id: course.school_id, teacher_id: course.teacher_id}

      for fun <- [
            fn -> Courses.one(authority: admin, filter: %{id: course.id}) end,
            fn -> Courses.update(course, %{title: "Art"}, admin) end,
            fn -> Courses.action("label", course, %{}, admin) end
          ] do
        {_result, events} = record(fun)
        assert [{_name, metadata}] = phase(events, :stop)
        assert metadata.ids == course_ids
        assert metadata.identity == user_id
        assert metadata.scopes == %{school_id: course.school_id}
      end
    end

    test "say what was asked for when nothing is found or the write is refused", context do
      %{course: course, admin: admin, outsider: outsider} = context
      foreign = insert(:teacher)

      {_result, events} = record(fn -> Courses.one(authority: outsider, filter: %{id: course.id}) end)
      assert [{:read, %{result: :not_found, ids: %{id: id}}}] = phase(events, :stop)
      assert id == course.id

      {_result, events} = record(fn -> Courses.update(course, %{teacher_id: foreign.id}, admin) end)
      assert [{:write, %{denied_by: :relationships, ids: %{teacher_id: teacher_id}}}] = phase(events, :stop)
      assert teacher_id == foreign.id
    end

    test "are hidden per model, together with every reference to it", %{course: course} do
      ids = %{id: course.id, school_id: course.school_id, teacher_id: course.teacher_id}

      secret =
        struct!(Hawk.TelemetryTest.Secret, id: course.id, school_id: course.school_id, teacher_id: course.teacher_id)

      assert Hawk.Telemetry.ids(secret) == Map.take(ids, [:teacher_id])

      pointer = struct!(Hawk.TelemetryTest.Pointer, id: course.id, secret_id: course.id, plain_id: 7)
      assert Hawk.Telemetry.ids(pointer) == %{id: course.id, plain_id: 7}

      # Ecto's own `redact: true` counts too.
      assert Hawk.Telemetry.ids(struct!(Hawk.TelemetryTest.Redacted, id: course.id)) == %{}
    end

    test "leave out keys that are not generated ids" do
      assert Hawk.Telemetry.ids(struct!(Hawk.TelemetryTest.Plain, id: 7)) == %{id: 7}
      assert Hawk.Telemetry.ids(struct!(Hawk.TelemetryTest.Plain, id: "19900101-1234")) == %{}
      assert Hawk.Telemetry.ids(%{id: 7}) == %{}
    end

    test "are hidden everywhere by name", %{course: course} do
      hide([:identity, :school_id])
      admin = Authority.new(:school_admin, Ecto.UUID.generate(), scopes: %{school_id: course.school_id})
      {_conn, events} = record(fn -> CoursesController.show(conn(admin), %{"id" => course.id}) end)

      dump = inspect(events, limit: :infinity)
      assert dump =~ course.id
      refute dump =~ admin.identity
      refute dump =~ course.school_id
    end

    test "a hidden field must exist" do
      assert_raise ArgumentError, ~r/hide_from_traces.*:techer_id/, fn ->
        defmodule Typo do
          use Hawk.Model, hide_from_traces: [:techer_id]

          model "typos" do
            field(:name, :string)
          end
        end
      end
    end
  end

  test "a request tells the whole story by itself", %{course: course, admin: admin} do
    foreign = insert(:teacher)

    update = fn attributes, relationships ->
      data = %{"type" => "courses", "id" => course.id, "attributes" => attributes, "relationships" => relationships}
      {_conn, events} = record(fn -> CoursesController.update(conn(admin), %{"id" => course.id, "data" => data}) end)
      assert {:request, metadata} = events |> phase(:stop) |> List.last()
      assert metadata.ids.id == course.id
      metadata
    end

    teacher = %{"teacher" => %{"data" => %{"type" => "teachers", "id" => foreign.id}}}
    assert %{result: :not_authorized, denied_by: :relationships} = update.(%{}, teacher)
    assert %{result: :invalid, invalid: [:title]} = update.(%{"title" => ""}, %{})

    metadata = update.(%{"title" => "Art"}, %{})
    assert metadata.result == :ok
    refute Map.has_key?(metadata, :denied_by) or Map.has_key?(metadata, :invalid)
  end

  defp hide(names) do
    previous = Application.fetch_env!(:hawk, :tracing)
    Application.put_env(:hawk, :tracing, hide: names)
    on_exit(fn -> Application.put_env(:hawk, :tracing, previous) end)
  end

  defp create_params(course, title \\ "Art") do
    %{
      "data" => %{
        "type" => "courses",
        "attributes" => %{"title" => title},
        "relationships" => %{
          "school" => %{"data" => %{"type" => "schools", "id" => course.school_id}},
          "teacher" => %{"data" => %{"type" => "teachers", "id" => course.teacher_id}}
        }
      }
    }
  end
end
