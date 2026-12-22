defmodule Videdal.Courses.PolicyTest do
  use Videdal.DatabaseCase, async: true

  alias Hawk.Authority
  alias Hawk.MutationContext
  alias Videdal.Course
  alias Videdal.Courses.Policy

  test "teachers are scoped by school and teacher" do
    authority = Authority.new(:teacher, 12, scopes: %{school_id: 7, teacher_id: 12})

    assert Policy.read_filter(authority) == %{school_id: 7, teacher_id: 12}
  end

  test "students are scoped by school for course reads" do
    authority = Authority.new(:student, 8, scopes: %{school_id: 7, student_id: 8})

    assert Policy.read_filter(authority) == %{school_id: 7}
  end

  test "unknown roles read no courses" do
    assert Policy.read_filter(Authority.new(:unknown, 1)) == :none
  end

  test "school admins can write courses in their own school only" do
    authority = Authority.new(:school_admin, 1, scopes: %{school_id: Videdal.school_id()})

    assert Policy.create?(context(authority, Videdal.school_id()))
    refute Policy.create?(context(authority, Videdal.other_school_id()))
  end

  defp context(authority, school_id) do
    %Course{}
    |> MutationContext.create(%{school_id: school_id}, authority)
    |> Hawk.Writer.cast([:school_id])
  end
end
