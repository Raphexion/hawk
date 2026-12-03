defmodule Videdal.CourseRosters.Policy do
  @moduledoc """
  Authorization policy for the Videdal `CourseRosters` resource.

  Rosters show only a course title and its enrollment count, so every signed-in
  Videdal role may read every row: `read(:all)` grants the roles listed in
  `config :hawk, :read_all`. Visitors cannot, because Videdal does not list
  `:public` there.
  """

  use Hawk.Policy

  read(:all)
  write(:never)
end
