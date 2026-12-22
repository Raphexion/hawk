defmodule Videdal.Teachers.Writer do
  @moduledoc """
  Writer pipeline module for the Videdal `Teachers` resource.
  """

  use Hawk.Writer.Resource,
    model: Videdal.Teacher,
    repo: Videdal.Repo,
    policy: Videdal.Teachers.Policy

  create do
    cast([:name, :school_id])
    validate_required([:name, :school_id])
  end

  update do
    cast([:name, :school_id])
  end

  delete(:default)
end
