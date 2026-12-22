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
  end

  update do
    cast([:school_id, :student_id, :course_id, :enrolled_on])
  end

  delete(:default)
end
