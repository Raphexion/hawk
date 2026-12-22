defmodule Hawk.JsonApi.MissingAuthorityError do
  @moduledoc false

  # Raised inside the JSON:API error boundary, which answers 401.
  defexception message: "request has no Hawk authority and the endpoint is not public"
end
