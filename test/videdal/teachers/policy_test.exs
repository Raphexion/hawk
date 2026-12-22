defmodule Videdal.Teachers.PolicyTest do
  use Videdal.DatabaseCase, async: true

  alias Hawk.Authority
  alias Hawk.MutationContext
  alias Videdal.Teacher
  alias Videdal.Teachers.Policy

  test "school admins are scoped by school" do
    authority = Authority.new(:school_admin, 1, scopes: %{school_id: 7})

    assert Policy.read_filter(authority) == %{school_id: 7}
  end

  test "teachers are scoped to their teacher record" do
    authority = Authority.new(:teacher, 12, scopes: %{school_id: 7, teacher_id: 12})

    assert Policy.read_filter(authority) == %{school_id: 7, teacher_id: 12}
  end

  test "students cannot read teacher records through this resource" do
    assert Policy.read_filter(Authority.new(:student, 1, scopes: %{school_id: 7})) == :none
  end

  test "school admins can write teachers in their own school only" do
    authority = Authority.new(:school_admin, 1, scopes: %{school_id: Videdal.school_id()})

    assert Policy.create?(context(authority, Videdal.school_id()))
    refute Policy.create?(context(authority, Videdal.other_school_id()))
  end

  defp context(authority, school_id) do
    %Teacher{}
    |> MutationContext.create(%{school_id: school_id}, authority)
    |> Hawk.Writer.cast([:school_id])
  end
end
