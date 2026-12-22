defmodule Videdal.Schools.Writer do
  @moduledoc """
  Writer pipeline module for the Videdal `Schools` resource.
  """

  use Hawk.Writer.Resource,
    model: Videdal.School,
    repo: Videdal.Repo,
    policy: Videdal.Schools.Policy

  create do
    cast([:name])
    validate_required([:name])
  end

  update do
    cast([:name])
  end

  delete(:default)
end
