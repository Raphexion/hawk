defmodule Hawk.Authority.Roles do
  @moduledoc false

  # Resolves a role that came from outside the application's code (a token
  # claim, a user row) against an application-declared allow-list. Role names
  # are never turned into atoms: only roles the allow-list already names can
  # be returned.
  #
  # An allow-list entry is either a role atom, matched by itself or by its
  # name as a string, or a `{"external name", :role}` pair.

  @reserved [:public, :system]

  @doc """
  Raises unless `roles` is a usable allow-list for `owner`.

  The reserved `:public` and `:system` roles cannot be granted from user data:
  visitors get `Hawk.Authority.public/1` and system access is built in code.
  """
  def validate!(roles, owner) when is_list(roles) and roles != [] do
    Enum.each(roles, fn
      {name, role} when is_binary(name) and is_atom(role) ->
        reject_reserved!(role, owner)

      role when is_atom(role) ->
        reject_reserved!(role, owner)

      other ->
        raise ArgumentError, "#{owner} :roles entries must be atoms or {string, atom} pairs, got: #{inspect(other)}"
    end)

    roles
  end

  def validate!(roles, owner) do
    raise ArgumentError, "#{owner} requires a non-empty :roles allow-list, got: #{inspect(roles)}"
  end

  @doc """
  Returns the allow-listed role for `value`, or nil when it is not allowed.
  """
  def resolve(value, roles) when is_atom(value) and not is_nil(value) do
    Enum.find_value(roles, fn
      ^value -> value
      {_name, ^value} -> value
      _other -> nil
    end)
  end

  def resolve(value, roles) when is_binary(value) do
    Enum.find_value(roles, fn
      {^value, role} -> role
      role when is_atom(role) -> if Atom.to_string(role) == value, do: role
      _other -> nil
    end)
  end

  def resolve(_value, _roles), do: nil

  defp reject_reserved!(role, owner) when role in @reserved do
    raise ArgumentError,
          "#{owner} :roles cannot include the reserved role #{inspect(role)}; " <>
            "visitors get Hawk.Authority.public/1 and system access is built with Hawk.Authority.system/1"
  end

  defp reject_reserved!(_role, _owner), do: :ok
end
