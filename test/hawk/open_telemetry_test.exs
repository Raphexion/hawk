defmodule Hawk.OpenTelemetryTest.CoursesController do
  use Hawk.JsonApi.Controller, resource: Videdal.Courses
end

defmodule Hawk.OpenTelemetryTest do
  # Handlers and the span exporter are global.
  use Videdal.DatabaseCase, async: false

  @moduletag :capture_log

  import Hawk.TestConn, only: [conn: 1]

  require Record

  alias Hawk.Authority
  alias Hawk.OpenTelemetryTest.CoursesController
  alias Videdal.Courses

  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  setup do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    course = insert(:course)
    {:ok, course: course, admin: Authority.new(:school_admin, 42, scopes: %{school_id: course.school_id})}
  end

  test "a request's reads and writes are nested under it, and it under the caller's span", context do
    parent = :otel_tracer.start_span(:opentelemetry.get_tracer(), "http", %{})
    token = :otel_ctx.attach(:otel_tracer.set_current_span(:otel_ctx.get_current(), parent))
    CoursesController.delete(conn(context.admin), %{"id" => context.course.id})

    assert :otel_tracer.current_span_ctx() == parent
    :otel_ctx.detach(token)
    :otel_span.end_span(parent)

    spans = spans(4)
    root = spans["http"]
    request = spans["hawk.request Videdal.Course delete"]
    assert span(request, :parent_span_id) == span(root, :span_id)

    for name <- ["hawk.read Videdal.Course one", "hawk.write Videdal.Course delete"] do
      assert span(spans[name], :parent_span_id) == span(request, :span_id)
      assert span(spans[name], :trace_id) == span(root, :trace_id)
    end

    assert %{
             "hawk.resource": "Videdal.Courses",
             "hawk.model": "Videdal.Course",
             "hawk.operation": "delete",
             "hawk.role": "school_admin",
             "hawk.result": "ok",
             "http.response.status_code": 204,
             "enduser.id": "42"
           } = attributes(request)

    assert attributes(request)[:"hawk.ids.id"] == context.course.id
    assert attributes(request)[:"hawk.scopes.school_id"] == context.course.school_id
  end

  test "a refusal says why, and is not an error", %{course: course} do
    outsider = Authority.new(:school_admin, "b", scopes: %{school_id: insert(:school).id})
    assert {:not_authorized, _} = Courses.update(course, %{title: "Art"}, outsider)

    [span] = Map.values(spans(1))
    assert %{"hawk.result": "not_authorized", "hawk.denied_by": "policy"} = attributes(span)
    assert span(span, :status) == :undefined
  end

  test "reads carry field names and the row count", %{admin: admin, course: course} do
    Courses.all(authority: admin, filter: %{school_id: course.school_id})
    [span] = Map.values(spans(1))
    assert %{"hawk.filters": ["school_id"], "hawk.count": 1} = attributes(span)
  end

  test "a crash marks the span as failed without its message, and restores the context" do
    before = :otel_ctx.get_current()

    assert_raise ArgumentError, fn -> Courses.all(authority: Authority.system(), sort: [asc: :secret]) end

    [span] = Map.values(spans(1))
    assert {:status, :error, ""} = span(span, :status)
    assert %{"exception.type": "ArgumentError"} = attributes(span)
    refute inspect(span) =~ "secret"
    assert :otel_ctx.get_current() == before
  end

  test "invalid input from a client is not an error, in the request or the read", %{admin: admin} do
    conn = CoursesController.index(conn(admin), %{"filter" => %{"id" => "not-an-id"}})
    assert conn.status == 400

    for {_name, span} <- spans(2) do
      assert %{"hawk.result": "invalid"} = attributes(span)
      assert span(span, :status) == :undefined
    end

    # The same value from the application itself is a bug, and stays one.
    assert_raise Ecto.Query.CastError, fn -> Courses.all(authority: admin, filter: %{id: "not-an-id"}) end
    assert [span] = Map.values(spans(1))
    assert {:status, :error, ""} = span(span, :status)
  end

  describe "LiveView" do
    test "a click is the parent of the reads and writes it causes", context do
      live([:live_view, :handle_event], %{event: "save", params: %{"title" => "private"}}, fn ->
        Courses.update(context.course, %{title: "Art"}, context.admin)
      end)

      spans = spans(2)
      live = spans["hawk.live MyAppWeb.CourseLive save"]
      write = spans["hawk.write Videdal.Course update"]
      assert span(write, :parent_span_id) == span(live, :span_id)

      assert attributes(live) == %{
               "hawk.view": "MyAppWeb.CourseLive",
               "hawk.operation": "handle_event",
               "hawk.event": "save",
               "hawk.live_action": "edit"
             }

      refute inspect(spans, limit: :infinity) =~ "private"
    end

    test "opening a page and changing its address are named after the callback", %{admin: admin} do
      private = %{params: %{"token" => "private"}, uri: "https://example.com/private", session: %{"a" => "private"}}

      for callback <- [:mount, :handle_params] do
        live([:live_view, callback], private, fn -> Courses.all(authority: admin) end)
        spans = spans(2)
        live = spans["hawk.live MyAppWeb.CourseLive #{callback}"]
        assert span(spans["hawk.read Videdal.Course all"], :parent_span_id) == span(live, :span_id)
        refute inspect(spans, limit: :infinity) =~ "private"
      end
    end

    test "a component's click names the component" do
      live([:live_component, :handle_event], %{component: MyAppWeb.GradeForm, event: "grade:save", params: %{}})
      span = spans(1)["hawk.live MyAppWeb.CourseLive grade:save"]
      assert %{"hawk.component": "MyAppWeb.GradeForm", "hawk.event": "grade:save"} = attributes(span)
    end

    test "an event name that no developer would write is not recorded" do
      # The browser sends the name, so it can hold anything.
      for event <- ["someone@example.com", "a b", "", String.duplicate("a", 65), "save\n", 42] do
        live([:live_view, :handle_event], %{event: event, params: %{}})
        span = spans(1)["hawk.live MyAppWeb.CourseLive [unknown event]"]
        assert attributes(span)[:"hawk.event"] == "[unknown event]"
      end
    end

    test "a crash marks the span as failed without its message" do
      before = :otel_ctx.get_current()

      assert_raise RuntimeError, fn ->
        live([:live_view, :handle_event], %{event: "save", params: %{}}, fn -> raise "private" end)
      end

      [span] = Map.values(spans(1))
      assert {:status, :error, ""} = span(span, :status)
      assert %{"exception.type": "RuntimeError"} = attributes(span)
      refute inspect(span) =~ "private"
      assert :otel_ctx.get_current() == before
    end

    # What Phoenix.LiveView emits around its callbacks.
    defp live(event, metadata, fun \\ fn -> :ok end) do
      socket = %Phoenix.LiveView.Socket{view: MyAppWeb.CourseLive, assigns: %{__changed__: %{}, live_action: :edit}}
      metadata = Map.put(metadata, :socket, socket)
      :telemetry.span([:phoenix | event], metadata, fn -> {fun.(), metadata} end)
    end
  end

  test "spans start with Hawk, unless the application turns tracing off", %{admin: admin} do
    # Nothing in this file set tracing up: Hawk did when it started.
    Courses.all(authority: admin)
    assert map_size(spans(1)) == 1

    on_exit(fn ->
      Application.put_env(:hawk, :tracing, true)
      :ok = Hawk.OpenTelemetry.setup()
    end)

    Hawk.OpenTelemetry.teardown()
    Application.put_env(:hawk, :tracing, false)
    :ok = Hawk.OpenTelemetry.setup()
    Courses.all(authority: admin)
    refute_receive {:span, _}, 20

    # An application that has not decided yet still gets spans.
    Application.delete_env(:hawk, :tracing)
    :ok = Hawk.OpenTelemetry.setup()
    :ok = Hawk.OpenTelemetry.setup()
    Courses.all(authority: admin)
    assert map_size(spans(1)) == 1
    refute_receive {:span, _}, 20

    Application.put_env(:hawk, :tracing, hdie: [:identity])
    assert_raise ArgumentError, ~r/config :hawk, :tracing/, &Hawk.OpenTelemetry.setup/0
  end

  defp spans(count) do
    for _ <- 1..count, into: %{} do
      assert_receive {:span, span}
      {span(span, :name), span}
    end
  end

  defp attributes(span), do: span |> span(:attributes) |> :otel_attributes.map()
end
