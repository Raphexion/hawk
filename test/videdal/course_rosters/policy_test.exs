defmodule Videdal.CourseRosters.PolicyTest do
  use ExUnit.Case, async: true

  import Hawk.Policy.Assertions

  alias Hawk.Authority
  alias Videdal.CourseRosters.Policy

  test "read(:all) grants every role in Videdal's :read_all list, and only those" do
    assert_read_matrix(Policy, [
      {Authority.system(), :all},
      {Authority.new(:principal, 1), :all},
      {Authority.new(:school_admin, 1), :all},
      {Authority.new(:teacher, 1), :all},
      {Authority.new(:student, 1), :all},
      {Authority.new(:parent, 1), :all},
      {Authority.public(), :none},
      {Authority.new(:unknown, 1), :none}
    ])
  end
end
