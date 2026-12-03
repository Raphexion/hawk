defmodule Hawk.PhoenixAuthTest do
  use ExUnit.Case, async: true

  alias Hawk.Authority
  alias Hawk.PhoenixAuth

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

  test "builds Hawk authority from a generated auth scope" do
    scope = Scope.for_user(%User{id: 12, role: "teacher", school_id: 7, teacher_id: 12})

    assert %Authority{role: :teacher, identity: 12, scopes: %{school_id: 7, teacher_id: 12}} =
             PhoenixAuth.authority_from_scope(scope,
               role_path: [:role],
               scopes: [school_id: [:school_id], teacher_id: [:teacher_id]]
             )
  end

  test "missing scope becomes readonly public authority" do
    assert %Authority{role: :public, public?: true, readonly?: true} =
             PhoenixAuth.authority_from_scope(nil, role_path: [:role])
  end

  test "plug assigns current scope and authority from a Bearer token" do
    token = Base.url_encode64("valid-token", padding: false)
    conn = %{assigns: %{}, req_headers: [{"authorization", "Bearer #{token}"}]}

    conn =
      PhoenixAuth.call(conn,
        authority:
          {PhoenixAuth, :authority_from_scope,
           [[role_path: [:role], scopes: [school_id: [:school_id], teacher_id: [:teacher_id]]]]},
        bearer: [accounts: Accounts, scope: Scope]
      )

    assert %Scope{} = conn.assigns.current_scope

    assert %Authority{role: :teacher, scopes: %{school_id: 7, teacher_id: 12}} =
             conn.assigns.hawk_authority

    refute Map.has_key?(conn.assigns, :authority)
  end

  test "on_mount assigns authority from current_scope" do
    socket = %{
      assigns: %{
        current_scope: Scope.for_user(%User{id: 12, role: "teacher", school_id: 7, teacher_id: 12})
      }
    }

    assert {:cont, socket} =
             PhoenixAuth.on_mount(
               {:mount_current_authority,
                [
                  authority:
                    {PhoenixAuth, :authority_from_scope,
                     [[role_path: [:role], scopes: [school_id: [:school_id], teacher_id: [:teacher_id]]]]}
                ]},
               %{},
               %{},
               socket
             )

    assert %Authority{role: :teacher, scopes: %{teacher_id: 12}} = socket.assigns.hawk_authority
  end

  @authority {PhoenixAuth, :authority_from_scope, [[role_path: [:role], scopes: [school_id: [:school_id]]]]}

  defp call_with_header(headers, opts \\ []) do
    conn = %{assigns: Keyword.get(opts, :assigns, %{}), req_headers: headers}
    PhoenixAuth.call(conn, authority: @authority, bearer: [accounts: Accounts, scope: Scope])
  end

  test "a user whose role resolves to nil becomes public authority instead of crashing" do
    scope = Scope.for_user(%User{id: 12, role: nil})

    assert %Authority{role: :public, public?: true, readonly?: true} =
             PhoenixAuth.authority_from_scope(scope, role_path: [:role])
  end

  test "role :system builds a system authority" do
    scope = Scope.for_user(%User{id: 1, role: "system"})

    assert %Authority{role: :system, identity: 1} =
             PhoenixAuth.authority_from_scope(scope, role_path: [:role])
  end

  test "role resolver and the default role are used when no role_path is given" do
    user = %User{id: 3, role: "ignored"}

    assert %Authority{role: :admin, identity: 3} =
             PhoenixAuth.authority_from_scope(Scope.for_user(user), role: fn %User{} -> "admin" end)

    assert %Authority{role: :user, identity: 3} = PhoenixAuth.authority_from_scope(Scope.for_user(user), [])
  end

  test "plug falls back to public authority without a usable bearer token" do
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

  test "plug accepts a lowercase bearer scheme and a header name in any case" do
    token = Base.url_encode64("valid-token", padding: false)

    for headers <- [[{"authorization", "bearer #{token}"}], [{"Authorization", "Bearer  #{token} "}]] do
      assert %Authority{role: :teacher} = call_with_header(headers).assigns.hawk_authority
    end
  end

  test "plug keeps an existing authority and prefers an existing scope over the bearer token" do
    existing = Authority.new(:admin, 1)
    token = Base.url_encode64("valid-token", padding: false)
    bearer = [{"authorization", "Bearer #{token}"}]

    assert call_with_header(bearer, assigns: %{hawk_authority: existing}).assigns.hawk_authority == existing

    scope = Scope.for_user(%User{id: 5, role: "student", school_id: 9})
    conn = call_with_header(bearer, assigns: %{current_scope: scope})

    assert conn.assigns.current_scope == scope
    assert %Authority{role: :student, identity: 5} = conn.assigns.hawk_authority
  end

  test "plug requires an :authority resolver" do
    assert_raise ArgumentError, ~r/requires :authority/, fn ->
      PhoenixAuth.call(%{assigns: %{}, req_headers: []}, [])
    end
  end

  test "normalize_role resolves a role string whose atom is not yet loaded" do
    # Use a deliberately-unique role string that no other code path loads as an
    # atom, so `String.to_existing_atom/1` would fail in isolation. The auth
    # path must not crash on role strings from the database that arrive before
    # their policy atom is loaded (the order-dependent crash that motivated
    # this fix).
    unique_role = "phoenix_auth_test_unique_role_#{System.unique_integer([:positive])}"

    scope = Scope.for_user(%User{id: 99, role: unique_role})

    assert %Authority{role: role_atom, identity: 99} =
             PhoenixAuth.authority_from_scope(scope, role_path: [:role])

    assert is_atom(role_atom)
    assert Atom.to_string(role_atom) == unique_role
  end
end
