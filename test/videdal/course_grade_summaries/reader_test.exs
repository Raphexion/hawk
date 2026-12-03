defmodule Videdal.CourseGradeSummaries.ReaderTest do
  use ExUnit.Case, async: true

  import Hawk.Policy.Assertions

  alias Hawk.Authority
  alias Videdal.CourseGradeSummaries.Reader

  test "declares summary filters" do
    assert Reader.filter_keys() == MapSet.new([:school_id, :course_id])
  end

  test "school roles read their own school's summaries; visitors and undeclared roles read none" do
    school_roles =
      for role <- [:school_admin, :teacher, :student, :parent] do
        [{Authority.new(role, 8, scopes: %{school_id: 7}), %{school_id: 7}}, {Authority.new(role, 8), :none}]
      end

    assert_read_matrix(
      Videdal.CourseGradeSummaries.Policy,
      [
        {Authority.system(), :all},
        {Authority.new(:principal, 1), :all},
        {Authority.public(), :none},
        {Authority.new(:unknown, 1), :none}
      ] ++ List.flatten(school_roles)
    )
  end
end
