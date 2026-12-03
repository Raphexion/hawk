defmodule Videdal.CourseGradeSummaries.Policy do
  use Hawk.Policy

  @moduledoc """
  Policy for read-only grade summary views.

  Summaries hold average scores, so each role sees only its own school, as in
  `Videdal.Schools.Policy`. Visitors are not granted anything.
  """

  read do
    role(:system, :all)
    role(:principal, :all)
    role(:school_admin, scopes: [:school_id])
    role(:teacher, scopes: [:school_id])
    role(:student, scopes: [:school_id])
    role(:parent, scopes: [:school_id])
  end

  write(:never)
end
