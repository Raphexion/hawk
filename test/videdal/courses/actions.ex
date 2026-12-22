defmodule Videdal.Courses.Actions do
  @moduledoc """
  Custom JSON:API actions for Videdal courses.
  """

  use Hawk.Actions

  alias Ecto.Changeset
  alias Hawk.{MutationContext, RepositoryBoundary, Writer}
  alias Videdal.{Course, Enrollments, Repo}
  alias Videdal.Courses.Policy

  action("open-registration",
    doc: "Open course registration and configure seats and waitlist capacity.",
    params: [
      seat_count: [
        type: :integer,
        doc: "Seats offered immediately when registration opens.",
        example: 2
      ],
      waitlist_count: [
        type: :integer,
        doc: "How many waitlist places should be tracked for this course.",
        example: 1
      ]
    ]
  )

  action("label",
    doc: "Check course labels against the curriculum vocabulary.",
    params: [
      labels: [
        type: {:array, :string},
        doc: "Curriculum labels, at most two.",
        schema: %{items: %{type: "string", enum: ["core", "elective", "lab"]}, maxItems: 2}
      ]
    ]
  )

  def label(%Course{} = course, params, authority) do
    labels = Map.get(params, :labels, [])

    context =
      course
      |> MutationContext.update(%{}, authority)
      |> MutationContext.validate_policy(&Policy.update?/1)

    context =
      if Enum.all?(labels, &(&1 in ["core", "elective", "lab"])),
        do: context,
        else: MutationContext.add_param_error(context, :labels, "contains an unknown label")

    case context.error do
      :none -> {:ok, course}
      :invalid -> {:invalid, context}
      :not_authorized -> {:not_authorized, context}
    end
  end

  action("close-registration",
    doc: "Close registration and finalize each student as enrolled, waitlisted, or rejected.",
    params: []
  )

  def open_registration(%Course{} = course, params, authority) do
    MutationContext.update(course, Map.put(params, :registration_state, "open"), authority)
    |> Writer.cast([:registration_state, :seat_count, :waitlist_count])
    |> Writer.validate_required([:seat_count, :waitlist_count])
    |> Writer.validate_changeset(&validate_registration_counts/1)
    |> MutationContext.validate_policy(&Policy.update?/1)
    |> RepositoryBoundary.update(Repo)
  end

  def close_registration(%Course{} = course, params, authority) do
    context =
      MutationContext.update(course, params, authority)
      |> Writer.validate(fn context ->
        if context.model.registration_state == "open" do
          :ok
        else
          {:error, :registration_state, "must be open before it can be closed"}
        end
      end)
      |> MutationContext.validate_policy(&Policy.update?/1)

    case context.error do
      :none -> finalize_registration(context)
      :invalid -> {:invalid, context}
      :not_authorized -> {:not_authorized, context}
    end
  end

  # Every write goes through a policy-checked boundary, and any failure rolls
  # back the enrollments that were already updated.
  defp finalize_registration(context) do
    Repo.transaction(fn ->
      with :ok <- finalize_enrollments(context.model, context.authority),
           {:ok, course} <- close_course(context) do
        course
      else
        failure -> Repo.rollback(failure)
      end
    end)
    |> case do
      {:ok, course} -> {:ok, course}
      {:error, failure} -> failure
    end
  end

  defp finalize_enrollments(course, authority) do
    [authority: authority, filter: %{course_id: course.id}]
    |> Enrollments.all()
    |> Enum.sort_by(&{&1.enrolled_on && Date.to_gregorian_days(&1.enrolled_on), &1.id})
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {enrollment, index}, :ok ->
      case Enrollments.Writer.finalize(enrollment, enrollment_status(index, course), authority) do
        {:ok, _enrollment} -> {:cont, :ok}
        failure -> {:halt, failure}
      end
    end)
  end

  defp close_course(context) do
    MutationContext.update(context.model, %{registration_state: "closed"}, context.authority)
    |> Writer.cast([:registration_state])
    |> MutationContext.validate_policy(&Policy.update?/1)
    |> RepositoryBoundary.update(Repo)
  end

  defp enrollment_status(index, course) do
    cond do
      index < course.seat_count -> "enrolled"
      index < course.seat_count + course.waitlist_count -> "waitlisted"
      true -> "rejected"
    end
  end

  defp validate_registration_counts(changeset) do
    changeset
    |> Changeset.validate_number(:seat_count, greater_than_or_equal_to: 0)
    |> Changeset.validate_number(:waitlist_count, greater_than_or_equal_to: 0)
  end

  # Two-phase action: create a grade and rename the course in one transaction.
  # `build: true` opts into the generated `submit_grade_change/3` (validate)
  # and `submit_grade_run/3` (commit), both projected from `build_submit_grade/3`.

  alias Videdal.{Courses, Grades}

  action("submit-grade",
    doc: "Create a grade and rename the course in one transaction.",
    build: true,
    params: [
      score: [type: :integer, doc: "Numeric grade.", example: 7],
      student_id: [type: :string, doc: "Student receiving the grade."]
    ]
  )

  def build_submit_grade(%Videdal.Course{} = course, params, authority) do
    Hawk.Multi.new()
    |> Hawk.Multi.create(
      :grade,
      Grades,
      %{score: params.score, student_id: params.student_id, course_id: course.id, school_id: course.school_id},
      authority
    )
    |> Hawk.Multi.update(:course, Courses, course, %{title: course.title <> " (graded)"}, authority)
  end
end
