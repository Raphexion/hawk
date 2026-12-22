defmodule Hawk.Reader.CursorTest do
  # Not async: one test removes the global :cursor_secret.
  use ExUnit.Case, async: false

  alias Hawk.Reader.Cursor
  alias Videdal.Course

  @sort [asc: :seat_count, asc: :title]

  defp sign(term), do: sign_binary(:erlang.term_to_binary(term))

  defp sign_binary(binary) do
    Plug.Crypto.MessageVerifier.sign(binary, Application.fetch_env!(:hawk, :cursor_secret))
  end

  test "round-trips the sort values of the last row, cast to the schema's types" do
    cursor = Cursor.encode(@sort, %Course{seat_count: 3, title: "Algebra"})

    assert Cursor.decode!(cursor, @sort, Course) == [3, "Algebra"]
  end

  test "rejects cursors that are not strings" do
    assert_raise Hawk.InputError, "page[after] must be a string", fn ->
      Cursor.decode!(%{"x" => 1}, @sort, Course)
    end
  end

  test "rejects signed cursors that were issued for another sort, version, or arity" do
    for payload <- [
          {1, [asc: :title], ["Algebra"]},
          {2, @sort, [3, "Algebra"]},
          {1, @sort, [3]},
          {1, @sort, :not_a_list},
          :unexpected
        ] do
      assert_raise Hawk.InputError, "invalid or stale page[after] cursor", fn ->
        Cursor.decode!(sign(payload), @sort, Course)
      end
    end
  end

  test "rejects signed cursors whose payload is not an Erlang term" do
    assert_raise Hawk.InputError, "invalid or stale page[after] cursor", fn ->
      Cursor.decode!(sign_binary("not a term"), @sort, Course)
    end
  end

  test "rejects signed values that do not cast to the sort field's type" do
    assert_raise Hawk.InputError, "invalid page[after] value for :seat_count", fn ->
      Cursor.decode!(sign({1, @sort, ["three", "Algebra"]}), @sort, Course)
    end
  end

  test "raises a clear error when no cursor secret is configured" do
    secret = Application.fetch_env!(:hawk, :cursor_secret)
    Application.delete_env(:hawk, :cursor_secret)
    on_exit(fn -> Application.put_env(:hawk, :cursor_secret, secret) end)

    refute Cursor.configured?()

    assert_raise Hawk.InputError, "cursor pagination is not configured", fn ->
      Cursor.encode(@sort, %Course{seat_count: 3, title: "Algebra"})
    end
  end
end
