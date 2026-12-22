defmodule Videdal do
  @moduledoc """
  Example application namespace used by Hawk's contract tests.

  Videdal models a small school application. Its resource folders follow the
  conventional resource layout (see `guides/resources.md`) so the tests double
  as study material for Hawk adopters.

  ## Access strategy

  Videdal follows the strategy in `guides/authentication.md`:

    * **Signed-in roles:** `:principal` (every school), and `:school_admin`,
      `:teacher`, `:student` and `:parent`, each carrying a `:school_id` scope
      and usually narrowed to their own school.
    * **Visitors** (`Hawk.Authority.public/0`) see only resources whose policy
      names `:public`, such as the course list (`Videdal.Courses.Policy`) and
      announcements. They never see grades, rosters or people.
    * **`read(:all)`** grants the signed-in roles above, listed once in
      `config :hawk, :read_all` (`config/test.exs`). `:public` is deliberately
      not on that list. `Videdal.CourseRosters.Policy` is the example.
    * **Writes** are scoped like reads, with `write do` blocks: a school admin
      changes only their own school, and a teacher grades only in the courses they
      teach (`Videdal.Grades.Policy`).
    * **`:system`** is used by tests and background work only; no user is ever
      given it.
  """

  def principal_id, do: "00000000-0000-0000-0000-000000000001"
  def school_admin_id, do: "00000000-0000-0000-0000-000000000002"
  def school_id, do: "00000000-0000-0000-0000-000000000007"
  def other_school_id, do: "00000000-0000-0000-0000-000000000009"
  def student_id, do: "00000000-0000-0000-0000-000000000008"
  def other_student_id, do: "00000000-0000-0000-0000-000000000010"
  def teacher_id, do: "00000000-0000-0000-0000-000000000012"
  def other_teacher_id, do: "00000000-0000-0000-0000-000000000013"
  def course_id, do: "00000000-0000-0000-0000-000000000003"
  def other_course_id, do: "00000000-0000-0000-0000-000000000004"
  def grade_id, do: "00000000-0000-0000-0000-000000000005"
  def enrollment_id, do: "00000000-0000-0000-0000-000000000006"
  def parent_id, do: "00000000-0000-0000-0000-000000000014"
  def other_parent_id, do: "00000000-0000-0000-0000-<PHONE_NUMBER_16>"
end
