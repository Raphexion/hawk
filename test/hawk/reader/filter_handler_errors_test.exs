defmodule Hawk.Reader.FilterHandlerErrorsTest.Handlers do
  def equality_only({:eq, value}) when is_boolean(value), do: :all
end

defmodule Hawk.Reader.FilterHandlerErrorsTest.Filters do
  use Hawk.Reader.FilterSet, schema: Videdal.School

  filter :nested do
    fn {:eq, value} ->
      Enum.each([value], fn :known -> :ok end)
      :all
    end
  end

  filter :local_capture do
    &equality_only/1
  end

  filter :remote_capture do
    &Hawk.Reader.FilterHandlerErrorsTest.Handlers.equality_only/1
  end

  defp equality_only({:eq, value}) when is_boolean(value), do: :all
end

defmodule Hawk.Reader.FilterHandlerErrorsTest.Reader do
  use Hawk.Reader.Resource,
    repo: Videdal.Repo,
    schema: Videdal.School,
    policy: Videdal.Schools.Policy

  filter :nested do
    fn {:eq, value} ->
      Enum.each([value], fn :known -> :ok end)
      :all
    end
  end

  filter :local_capture do
    &equality_only/1
  end

  filter :remote_capture do
    &Hawk.Reader.FilterHandlerErrorsTest.Handlers.equality_only/1
  end

  defp equality_only({:eq, value}) when is_boolean(value), do: :all
end

defmodule Hawk.Reader.FilterHandlerErrorsTest do
  use ExUnit.Case, async: true

  alias Hawk.Reader.FilterCompiler
  alias __MODULE__.{Filters, Reader}

  for owner <- [Filters, Reader] do
    @owner owner

    test "#{owner} preserves nested callback clause errors" do
      assert compile(@owner, :nested, {:eq, :known}).wheres == []

      assert_raise FunctionClauseError, fn ->
        compile(@owner, :nested, {:eq, :unknown})
      end
    end

    for key <- [:local_capture, :remote_capture] do
      @key key

      test "#{owner} reports unsupported operators and values for #{key}" do
        assert compile(@owner, @key, {:eq, true}).wheres == []

        for {operator, operand} <- [neq: true, eq: "yes"] do
          assert_raise Hawk.InputError,
                       "filter #{inspect(to_string(@key))} does not support operator #{inspect(operator)} with the given value",
                       fn -> compile(@owner, @key, {operator, operand}) end
        end
      end
    end
  end

  defp compile(owner, key, value) do
    handlers =
      case owner do
        Filters -> Filters.__hawk_filter_set__().filter_handlers
        Reader -> Reader.filter_handlers()
      end

    FilterCompiler.compile(Videdal.School, Videdal.School, %{key => value}, handlers)
  end
end
