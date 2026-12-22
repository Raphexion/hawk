defmodule Videdal.Enrollments.Writer do
  @moduledoc """
  Writer pipeline module for the Videdal `Enrollments` resource.
  """

  use Hawk.Writer.Resource,
    model: Videdal.Enrollment,
    repo: Videdal.Repo,
    policy: Videdal.Enrollments.Policy

  create do
    cast([:school_id, :student_id, :course_id, :enrolled_on])
    validate_required([:school_id, :student_id, :course_id])
    # The policy scopes the enrollment itself; this checks the records it points at.
    authorize_relationships([:student, :course])
  end

  # An enrollment stays with its student.
  update do
    cast([:school_id, :course_id, :enrolled_on])
    authorize_relationships([:course])
  end

  delete(:default)

  @doc """
  Records the outcome of a closed registration.

  The status is not part of `update`, so clients can only change it through the
  course's `close-registration` action.
  """
  def finalize(%Videdal.Enrollment{} = enrollment, status, authority) do
    enrollment
    |> Hawk.MutationContext.update(%{registration_status: status}, authority)
    |> Hawk.Writer.cast([:registration_status])
    |> Hawk.MutationContext.validate_policy(&Videdal.Enrollments.Policy.update?/1)
    |> Hawk.RepositoryBoundary.update(Videdal.Repo)
  end
end
