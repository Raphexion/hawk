defmodule Hawk.InputError do
  @moduledoc """
  Raised when a caller-supplied value is invalid: a malformed filter operand, an
  unknown sort or include, a page size above the maximum, a stale cursor.

  Hawk's JSON:API controllers answer it with a `400` that carries the message, so
  the message must be safe to show to a client. `Plug` and Phoenix also map it to
  `400` when it escapes a host controller.

  Raise it from a custom filter to reject a value. An `ArgumentError` raised by a
  custom filter counts as the same thing, because parsing functions raise it.
  Anywhere else an `ArgumentError` is a bug and stays a server error.
  """

  defexception message: "invalid input", plug_status: 400
end
