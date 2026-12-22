defmodule Hawk.ErrorTest do
  use ExUnit.Case, async: true

  alias Hawk.Authority
  alias Hawk.Errors
  alias Hawk.MutationContext
  alias Videdal.{ExternalCourse, Grade, Grades, Student}

  @course_id Videdal.course_id()
  @grade_id Videdal.grade_id()
  @parent_id Videdal.parent_id()
  @school_id Videdal.school_id()
  @student_id Videdal.student_id()
  @teacher_id Videdal.teacher_id()

  test "constructors build JSON:API error objects" do
    assert Hawk.Error.invalid_attribute(:title, "can't be blank") == %Hawk.Error{
             status: 422,
             code: :invalid,
             title: "Invalid attribute",
             detail: "can't be blank",
             source: %{pointer: "/data/attributes/title"}
           }

    assert Hawk.Error.invalid("/data/relationships/teacher", "does not exist").title == "Invalid relationship"
    assert Hawk.Error.invalid("/data/attributes/title", "is invalid").title == "Invalid attribute"

    assert Hawk.Error.error("boom") == %Hawk.Error{status: 500, code: :error, title: "Error", detail: "boom"}
  end

  test "unauthorized writer results carry a canonical operation-aware error" do
    grade = %Grade{
      id: @grade_id,
      score: 10,
      school_id: @school_id,
      student_id: @student_id,
      course_id: @course_id
    }

    authority =
      Authority.new(:parent, @parent_id, scopes: %{school_id: @school_id, parent_id: @parent_id})

    assert {:not_authorized, context} = Grades.update(grade, %{score: 12}, authority)

    assert context.operation == :update

    assert context.meta.authorization_error == %Hawk.Error{
             status: 403,
             code: :not_authorized,
             title: "Not authorized",
             detail: "You are not allowed to update this grade.",
             source: nil
           }
  end

  test "unauthorized results convert to JSON:API errors" do
    grade = %Grade{
      id: @grade_id,
      score: 10,
      school_id: @school_id,
      student_id: @student_id,
      course_id: @course_id
    }

    authority =
      Authority.new(:parent, @parent_id, scopes: %{school_id: @school_id, parent_id: @parent_id})

    result = Grades.update(grade, %{score: 12}, authority)

    assert Errors.to_json_api(Videdal.Grades.JsonApi, result) == %{
             errors: [
               %{
                 status: "403",
                 code: "not_authorized",
                 title: "Not authorized",
                 detail: "You are not allowed to update this grade."
               }
             ]
           }
  end

  test "invalid results convert to JSON:API source pointers" do
    authority =
      Authority.new(:teacher, @teacher_id, scopes: %{school_id: @school_id, teacher_id: @teacher_id})

    result =
      Grades.create(%{score: 12, school_id: @school_id, student_id: @student_id}, authority)

    assert %{errors: [error]} = Errors.to_json_api(Videdal.Grades.JsonApi, result)
    assert error.status == "422"
    assert error.code == "invalid"
    # course_id is the foreign key of the `:course` relationship, so the pointer
    # targets the external relationship name a client sent, not the internal FK.
    assert error.source == %{pointer: "/data/relationships/course"}
    assert error.title == "Invalid relationship"
    assert error.detail =~ "can't be blank"
  end

  test "invalid results map a source-renamed attribute to its external pointer" do
    # Videdal.ExternalCourses declares attribute(:name, source: :title). A
    # changeset error on the internal :title must render at /data/attributes/name
    # — the pointer the client can actually see in the spec.
    context =
      %ExternalCourse{}
      |> MutationContext.create(%{}, Authority.system())
      |> MutationContext.add_error(:title, "can't be blank")

    assert %{errors: [error]} = Errors.to_json_api(Videdal.ExternalCourses.JsonApi, {:invalid, context})
    assert error.source == %{pointer: "/data/attributes/name"}
    assert error.title == "Invalid attribute"
  end

  test "invalid results convert to LiveView-friendly errors" do
    authority =
      Authority.new(:teacher, @teacher_id, scopes: %{school_id: @school_id, teacher_id: @teacher_id})

    result =
      Grades.create(%{score: 12, school_id: @school_id, student_id: @student_id}, authority)

    assert Errors.to_live_view(result) == {:error, %{course_id: ["can't be blank"]}}
  end

  test "invalid results tolerate non-stringable validation metadata" do
    type = {:parameterized, {Ecto.Enum, %{mappings: [web: "web"]}}}

    context =
      %Student{}
      |> MutationContext.create(%{}, Authority.system())
      |> MutationContext.add_error(:app_name, "is invalid for %{type}", type: type)

    assert %{errors: [%{detail: detail}]} = Errors.to_json_api(Videdal.Students.JsonApi, {:invalid, context})
    assert detail =~ "is invalid for"
    assert detail =~ "Ecto.Enum"
  end

  test "errors expose canonical structs before adapter rendering" do
    assert [error] = Errors.to_errors(Hawk.Error.bad_request("bad filter"))

    assert error == %Hawk.Error{
             status: 400,
             code: :bad_request,
             title: "Bad request",
             detail: "bad filter",
             source: nil
           }

    assert Errors.to_json_api(Videdal.Courses.JsonApi, error) == %{
             errors: [
               %{status: "400", code: "bad_request", title: "Bad request", detail: "bad filter"}
             ]
           }
  end

  test "error messages can name a list of values" do
    context =
      %Videdal.Course{}
      |> Hawk.MutationContext.create(%{}, Hawk.Authority.system())
      |> Hawk.MutationContext.add_error(:title, "must be one of %{values} (%{type})",
        values: [:draft, "open", 3],
        type: {:array, :string},
        unused: %{a: self()}
      )

    assert Hawk.Errors.to_live_view({:invalid, context}) ==
             {:error, %{title: ["must be one of draft, open, 3 ({:array, :string})"]}}
  end
end
