# Authentication and authority

[Back to Hawk](../README.md#guides)

## Choosing an access strategy

Hawk distinguishes three kinds of caller, and never turns one into another:

| Caller | Authority | Produced by |
|---|---|---|
| Visitor (not signed in) | `Hawk.Authority.public()`: role `:public`, readonly | Hawk, when there is no user |
| Signed-in user | `Hawk.Authority.new(role, identity, scopes: ...)` | your auth bridge, with `role` on an allow-list you declare |
| System | `Hawk.Authority.system()` | your code only, never user data |

Every grant is explicit:

- **Visitors see nothing** unless a policy names `:public`, e.g.
  `role(:public, :all)` for a public course catalogue. They can never write.
- **`read(:all)` means the roles you list once** for the whole application:

  ```elixir
  # config/config.exs
  config :hawk, :read_all, [:system, :admin, :teacher, :student]
  ```

  Add `:public` only if visitors may read every row of each resource that
  uses `read(:all)`. Policies with `read(:all)` do not compile until this list
  exists.
- **Signed-in users need an allow-listed role.** `Hawk.PhoenixAuth` and
  `Hawk.Token.JWT` take a `:roles` list. A user whose role is missing or not
  listed is rejected (`Hawk.PhoenixAuth.UnknownRoleError`, rendered as 403),
  never downgraded to visitor access. `:public` and `:system` are reserved and
  cannot come from a user row or a token claim.

## Access-token authentication

Hawk can turn a verified Bearer access token into a `Hawk.Authority`. Keep the
long-lived API credential in the agent runtime or a token broker and exchange
it for a short-lived access token. Do not give the API credential to a model or
put either credential in URLs or logs.

For a non-technical explanation of the teacher-to-agent flow, see the
[access-token authentication guide](access-token-authentication.md).

For JWT access tokens, use `Hawk.Token.JWT` with an application-owned role
allowlist and a strict issuer and audience:

```elixir
plug Hawk.Token.BearerPlug,
  required: true,
  verifier: {Hawk.Token.JWT, :verify},
  verifier_opts: [
    key: MyApp.TokenKey.jwk(),
    issuer: "https://auth.example",
    audience: "my-hawk-api",
    roles: [:agent, :admin],
    authority_builder: {MyApp.Auth, :authority_from_claims}
  ]
```

The verifier validates the signature, issuer, audience, issued-at, and expiry
claims before constructing an authority. `authority_builder` is optional and
runs only after those checks, so applications can resolve database-backed
identities or map custom claims to Hawk scopes. Access tokens should normally live for
5–15 minutes. JWTs are bearer credentials: a leaked token remains usable until
it expires, so use HTTPS, narrow scopes, and revoke the long-lived credential at
the token issuer. Hawk does not provide a token endpoint or own credential
storage; applications remain responsible for issuance, rotation, revocation,
and secret storage.

If you are trying Hawk in a fresh Phoenix app, start with one existing Ecto schema
and build the resource siblings around it. Hawk expects the app to own the Repo,
migrations, authentication, endpoint, and router; Hawk owns the reusable resource
boundary on top.

## Authority

Hawk does not authenticate users itself. Apps can use the small session/assign
convention helpers to carry an already-resolved authority through controllers and
LiveViews:

```elixir
authority = MyAppWeb.Auth.authority_for(conn)
conn = Hawk.Authority.Plug.call(conn, resolver: fn _conn -> authority end)

session_authority = Hawk.Authority.Session.dump(authority)
authority = Hawk.Authority.Session.authority_or_public(session)
```

`Hawk.PhoenixAuth` is the phx.gen.auth-specific bridge. In Plug pipelines it can
read an existing `current_scope` or a URL-safe Base64 Bearer session token,
convert that scope to a Hawk authority, and assign `:hawk_authority` for JSON:API
controllers. In LiveView `on_mount`, use it after the generated `UserAuth` hook
has assigned `current_scope`.

```elixir
plug Hawk.PhoenixAuth,
  authority:
    {Hawk.PhoenixAuth, :authority_from_scope,
     [[roles: [:admin, :teacher, :student], role_path: [:role], scopes: [school_id: [:school_id]]]]}
```

`Hawk.Authority.Plug` / `Hawk.Authority.Session` are lower-level generic helpers
for apps that are not using the phx.gen.auth scope shape. JSON:API controllers
read their `:hawk_authority` assign directly. A request without one gets readonly
public access if the controller or query route declares `public: true`, and a
`401` otherwise. It never gets system access. Both plugs assign the public
authority to visitors, so behind them the resource policy decides.
