defmodule Videdal.PolicyCheckedCourses.Writer do
  @moduledoc false

  use Hawk.Writer.Resource,
    model: Videdal.Course,
    repo: Videdal.Repo,
    policy: Videdal.PolicyCheckedCourses.Policy

  create do
    cast([:title, :registration_state, :seat_count, :waitlist_count, :school_id, :teacher_id])
  end

  update do
    cast([:title, :registration_state, :seat_count, :waitlist_count, :school_id, :teacher_id])
  end

  delete(:default)
end
