defmodule Videdal.Courses.Policy do
  use Hawk.Policy

  @moduledoc """
  Authorization policy for the Videdal `Courses` resource.

  Visitors (`:public`) browse the whole course catalogue. Once signed in, a
  user works within their own school, so school roles see only that school's
  courses (and teachers only their own). Signed-in roles never inherit what
  `:public` can see: each role states the view it should work with.
  """

  read do
    role(:system, :all)
    role(:public, :all)
    role(:principal, :all)
    role(:school_admin, scopes: [:school_id])
    role(:teacher, scopes: [:school_id, :teacher_id])
    role(:student, scopes: [:school_id])
    role(:parent, scopes: [:school_id])
  end

  write do
    role(:principal, :all)
    role(:school_admin, scopes: [:school_id])
  end
end
