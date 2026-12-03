defmodule Hawk.PhoenixAuthTest do
  use ExUnit.Case, async: true

  alias Hawk.Authority
  alias Hawk.PhoenixAuth
  alias Hawk.PhoenixAuth.UnknownRoleError

  defmodule User do
    defstruct [:id, :role, :school_id, :teacher_id]
  end

  defmodule Scope do
    defstruct [:user]

    def for_user(user), do: %__MODULE__{user: user}
  end

  defmodule Accounts do
    def get_user_by_session_token("valid-token") do
      {%User{id: 12, role: "teacher", school_id: 7, teacher_id: 12}, :token_record}
    end

    def get_user_by_session_token(_token), do: nil
  end

  @scope_opts [
    roles: [:teacher, :student],
    role_path: [:role],
    scopes: [school_id: [:school_id], teacher_id: [:teacher_id]]
  ]
  @authority {PhoenixAuth, :authority_from_scope, [@scope_opts]}

  defp call_with_header(headers, opts \\ []) do
    conn = %{assigns: Keyword.get(opts, :assigns, %{}), req_headers: headers}
    PhoenixAuth.call(conn, authority: @authority, bearer: [accounts: Accounts, scope: Scope])
  end

  defp valid_bearer, do: [{"authorization", "Bearer " <> Base.url_encode64("valid-token", padding: false)}]

  describe "authority_from_scope/2" do
    test "builds an authority for a user whose role is on the allow-list" do
      scope = Scope.for_user(%User{id: 12, role: "teacher", school_id: 7, teacher_id: 12})

      assert %Authority{role: :teacher, identity: 12, scopes: %{school_id: 7, teacher_id: 12}} =
               PhoenixAuth.authority_from_scope(scope, @scope_opts)
    end

    test "matches atom roles and {stored name, role} pairs" do
      scope = Scope.for_user(%User{id: 1, role: :teacher})
      assert %Authority{role: :teacher} = PhoenixAuth.authority_from_scope(scope, @scope_opts)

      scope = Scope.for_user(%User{id: 1, role: "TEACHER"})
      opts = Keyword.put(@scope_opts, :roles, [{"TEACHER", :teacher}])
      assert %Authority{role: :teacher} = PhoenixAuth.authority_from_scope(scope, opts)
    end

    test "a visitor without a user becomes readonly public authority" do
      assert %Authority{role: :public, public?: true, readonly?: true} =
               PhoenixAuth.authority_from_scope(nil, @scope_opts)

      assert %Authority{role: :public, public?: true} =
               PhoenixAuth.authority_from_scope(%Scope{user: nil}, @scope_opts)
    end

    test "a signed-in user with a missing or unlisted role is rejected, never downgraded to a visitor" do
      for role <- [nil, "admin", :admin, "public", "system", 42] do
        scope = Scope.for_user(%User{id: 12, role: role})

        error = assert_raise UnknownRoleError, fn -> PhoenixAuth.authority_from_scope(scope, @scope_opts) end
        assert error.role == role
        assert Plug.Exception.status(error) == 403
      end
    end

    test "role names that are not already atoms are rejected without creating atoms" do
      name = "phoenix_auth_test_unknown_role_#{System.unique_integer([:positive])}"
      scope = Scope.for_user(%User{id: 12, role: name})

      assert_raise UnknownRoleError, fn -> PhoenixAuth.authority_from_scope(scope, @scope_opts) end
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "role resolver and the default :user role also go through the allow-list" do
      user = %User{id: 3, role: "ignored"}

      assert %Authority{role: :admin, identity: 3} =
               PhoenixAuth.authority_from_scope(Scope.for_user(user), roles: [:admin], role: fn %User{} -> "admin" end)

      assert %Authority{role: :user, identity: 3} =
               PhoenixAuth.authority_from_scope(Scope.for_user(user), roles: [:user])

      assert_raise UnknownRoleError, fn -> PhoenixAuth.authority_from_scope(Scope.for_user(user), roles: [:admin]) end
    end

    test "requires a role allow-list without the reserved roles" do
      scope = Scope.for_user(%User{id: 1, role: "teacher"})

      assert_raise ArgumentError, ~r/requires a non-empty :roles allow-list/, fn ->
        PhoenixAuth.authority_from_scope(scope, role_path: [:role])
      end

      for reserved <- [:system, :public, {"admin", :system}] do
        assert_raise ArgumentError, ~r/cannot include the reserved role/, fn ->
          PhoenixAuth.authority_from_scope(scope, roles: [:teacher, reserved], role_path: [:role])
        end
      end
    end
  end

  describe "call/2" do
    test "assigns current scope and authority from a Bearer token" do
      conn = call_with_header(valid_bearer())

      assert %Scope{} = conn.assigns.current_scope
      assert %Authority{role: :teacher, scopes: %{school_id: 7, teacher_id: 12}} = conn.assigns.hawk_authority
      refute Map.has_key?(conn.assigns, :authority)
    end

    test "falls back to public authority without a usable bearer token" do
      for headers <- [
            [],
            [{"authorization", "Bearer " <> Base.url_encode64("wrong-token", padding: false)}],
            [{"authorization", "Basic dXNlcjpwYXNz"}],
            [{"authorization", "Bearer"}]
          ] do
        conn = call_with_header(headers)

        assert %Authority{role: :public, public?: true} = conn.assigns.hawk_authority
        refute Map.has_key?(conn.assigns, :current_scope)
      end
    end

    test "accepts a lowercase bearer scheme and a header name in any case" do
      token = Base.url_encode64("valid-token", padding: false)

      for headers <- [[{"authorization", "bearer #{token}"}], [{"Authorization", "Bearer  #{token} "}]] do
        assert %Authority{role: :teacher} = call_with_header(headers).assigns.hawk_authority
      end
    end

    test "keeps an existing authority and prefers an existing scope over the bearer token" do
      existing = Authority.new(:admin, 1)
      assert call_with_header(valid_bearer(), assigns: %{hawk_authority: existing}).assigns.hawk_authority == existing

      scope = Scope.for_user(%User{id: 5, role: "student", school_id: 9})
      conn = call_with_header(valid_bearer(), assigns: %{current_scope: scope})

      assert conn.assigns.current_scope == scope
      assert %Authority{role: :student, identity: 5} = conn.assigns.hawk_authority
    end

    test "rejects a signed-in user with an unlisted role" do
      scope = Scope.for_user(%User{id: 5, role: "janitor"})

      assert_raise UnknownRoleError, fn -> call_with_header([], assigns: %{current_scope: scope}) end
    end

    test "requires an :authority resolver" do
      assert_raise ArgumentError, ~r/requires :authority/, fn ->
        PhoenixAuth.call(%{assigns: %{}, req_headers: []}, [])
      end
    end
  end

  describe "on_mount/4" do
    test "assigns authority from current_scope" do
      socket = %{
        assigns: %{current_scope: Scope.for_user(%User{id: 12, role: "teacher", school_id: 7, teacher_id: 12})}
      }

      assert {:cont, socket} =
               PhoenixAuth.on_mount({:mount_current_authority, [authority: @authority]}, %{}, %{}, socket)

      assert %Authority{role: :teacher, scopes: %{teacher_id: 12}} = socket.assigns.hawk_authority
    end

    test "rejects a signed-in user with an unlisted role" do
      socket = %{assigns: %{current_scope: Scope.for_user(%User{id: 12, role: nil})}}

      assert_raise UnknownRoleError, fn ->
        PhoenixAuth.on_mount({:mount_current_authority, [authority: @authority]}, %{}, %{}, socket)
      end
    end
  end
end
