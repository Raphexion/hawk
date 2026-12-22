defmodule Videdal.Grades.Writer do
  @moduledoc """
  Writer pipeline module for the Videdal `Grades` resource.
  """

  use Hawk.Writer.Resource,
    model: Videdal.Grade,
    repo: Videdal.Repo,
    policy: Videdal.Grades.Policy

  create do
    cast([:score, :school_id, :student_id, :course_id])
    validate_required([:score, :school_id, :student_id, :course_id])
    # The policy scopes the grade itself; this checks the records it points at.
    authorize_relationships([:student, :course])
  end

  # A grade stays with its student.
  update do
    cast([:score, :school_id, :course_id])
  end

  delete(:default)
end
