defmodule Hawk.PolicyReadAllTest do
  # Not async: these tests change the global :hawk, :read_all config while compiling policies.
  use ExUnit.Case, async: false

  alias Hawk.Authority

  setup do
    read_all = Application.fetch_env!(:hawk, :read_all)
    on_exit(fn -> Application.put_env(:hawk, :read_all, read_all) end)
  end

  defp compile_all_policy(read_all) do
    if is_nil(read_all),
      do: Application.delete_env(:hawk, :read_all),
      else: Application.put_env(:hawk, :read_all, read_all)

    name = Module.concat(__MODULE__, "Policy#{System.unique_integer([:positive])}")

    Code.compile_quoted(
      quote do
        defmodule unquote(name) do
          use Hawk.Policy
          read(:all)
          write(:never)
        end
      end
    )

    name
  end

  test "read(:all) grants exactly the roles the application lists" do
    policy = compile_all_policy([:system, :teacher])

    assert policy.read_filter(Authority.system()) == :all
    assert policy.read_filter(Authority.new(:teacher, 1)) == :all
    assert policy.read_filter(Authority.new(:student, 1)) == :none
    assert policy.__hawk_policy__().read == [system: :all, teacher: :all]
  end

  test "visitors read only when the application lists :public" do
    assert compile_all_policy([:teacher]).read_filter(Authority.public()) == :none
    assert compile_all_policy([:teacher, :public]).read_filter(Authority.public()) == :all
  end

  test "read(:all) does not compile until the application defines :all" do
    for read_all <- [nil, [], :teacher] do
      assert_raise ArgumentError, ~r/read\(:all\) needs the application to define which roles :all means/, fn ->
        compile_all_policy(read_all)
      end
    end
  end

  test "the :all list must contain role atoms" do
    for roles <- [["teacher"], [:teacher, nil], [:_]] do
      assert_raise ArgumentError, ~r/must list role atoms/, fn -> compile_all_policy(roles) end
    end
  end
end
