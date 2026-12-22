defmodule Videdal.Enrollments.PolicyTest do
  use Videdal.DatabaseCase, async: true

  alias Hawk.Authority
  alias Hawk.MutationContext
  alias Videdal.Enrollment
  alias Videdal.Enrollments.Policy

  test "students are scoped to their enrollments" do
    authority = Authority.new(:student, 8, scopes: %{school_id: 7, student_id: 8})

    assert Policy.read_filter(authority) == %{school_id: 7, student_id: 8}
  end

  test "teachers are scoped by school for enrollment reads" do
    authority = Authority.new(:teacher, 12, scopes: %{school_id: 7, teacher_id: 12})

    assert Policy.read_filter(authority) == %{school_id: 7}
  end

  test "unknown roles read no enrollments" do
    assert Policy.read_filter(Authority.new(:unknown, 1)) == :none
  end

  test "school admins can write enrollments in their own school only" do
    authority = Authority.new(:school_admin, 1, scopes: %{school_id: Videdal.school_id()})

    assert Policy.create?(context(authority, Videdal.school_id()))
    refute Policy.create?(context(authority, Videdal.other_school_id()))
  end

  defp context(authority, school_id) do
    %Enrollment{}
    |> MutationContext.create(%{school_id: school_id}, authority)
    |> Hawk.Writer.cast([:school_id])
  end
end
