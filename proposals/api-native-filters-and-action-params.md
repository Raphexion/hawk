# Proposal: API-native filters and action params

Status: implemented on branch `api-native-gaps`, unreleased. Target: v0.15.0.

## Why

James is moving its character studio onto Hawk resources and actions, so that
the browser, API clients and agents all go through one contract. That work
turned up four places where the contract Hawk publishes is wider or vaguer than
what the application actually supports. James worked around each of them; the
workarounds belong in Hawk.

1. **Server-only filters are public.** A Reader filter written for a policy
   scope (`visible_to`) or a LiveView (`kind`) is also an HTTP filter and is
   listed in OpenAPI. Clients find it, send it, and get behaviour nobody designed
   for them.
2. **An unsupported operator is a 500.** Custom handlers are `fn` clauses over
   `{operator, value}`. Most only match `{:eq, _}`. `filter[kind][neq]=x`
   raises `FunctionClauseError`, which the error boundary renders as a 500.
   James wraps 21 handlers across 15 readers in an `eq_only/2` helper to turn
   that into a 400.
3. **Action param errors point at the wrong place.** An action reads its input
   from `meta`, but a changeset error on `:keys` renders as
   `source.pointer: /data/attributes/keys`, an attribute the resource does not
   have. Clients cannot map the error back to the value they sent.
4. **Action params cannot describe their shape.** `params:` keeps only `:type`,
   `:doc` and `:example`. An array of trait keys from a fixed vocabulary, or a
   list capped at three, is published as a bare `array of string`.

## What changes

### A. `internal: true` on filters

```elixir
filter(:kind, internal: true)

filter :visible_to, internal: true do
  fn {:eq, user_id} -> dynamic([root: row], row.owner_id == ^user_id) end
end
```

- Works on column, custom, object-valued and coordinate filters, in Readers
  and in `Hawk.Reader.FilterSet`.
- Readers gain `public_filter_keys/0` and `internal_filter_keys/0`.
  `filter_keys/0` is unchanged and still lists every key, so policy scopes,
  `Hawk.Query` source mappings, contract validation and server code keep
  working.
- The JSON:API request parser checks `public_filter_keys/0`, so internal keys
  get `400 unknown filter key`.
- OpenAPI (the key list, integer keys, object and coordinate filter schemas)
  and the plans spec use the public keys only.
- A `Hawk.Query` may map a public query filter onto an internal source filter.
  The query is the public contract, and it names the mapping explicitly.

### B. Unmatched handler clauses are client errors

`Hawk.Reader.FilterCompiler` rescues a `FunctionClauseError` from the handler
call and re-raises it as `ArgumentError` (a 400 through the error boundary):

> filter "kind" does not support operator :neq with the given value

It translates only unmatched clauses of the function returned by the filter
block. Generated wrappers pass that function to the error boundary, which
compares its exact module, name and arity with the failing function. This works
for anonymous functions and local or remote captures. A clause error in a helper
or nested callback the handler calls still propagates as a 500, so real bugs stay
visible.

A declarative `operators: [:eq, :in]` option was considered. It would also let
OpenAPI document the operators each filter supports. It is left for later: the
clauses already say which operators a handler supports, and B needs no
migration.

### C. `MutationContext.add_param_error/4`

```elixir
MutationContext.add_param_error(context, :keys, "must list at most %{count} traits", count: 3)
```

It adds a normal changeset error, carrying a private `:hawk_pointer` option.
`Hawk.Errors` renders it with `source.pointer: /meta/keys`. LiveView error maps
are unchanged: the message is keyed by `:keys` and the option is never
interpolated. `add_error/4` behaves as before.

### D. `:schema` on action params

```elixir
keys: [
  type: {:array, :string},
  schema: %{items: %{type: "string", enum: ["brave", "curious"]}, maxItems: 3}
]
```

The map is merged over the generated param schema, the same shallow merge that
attribute `schema:` overrides already use. A non-map raises at compile time.
The plans spec carries it too. `:schema` documents; it does not validate. The
handler validates, reporting through C.

Making D work also fixed a latent bug: `mix hawk.plans.spec` crashed encoding
any action with a composite param type such as `{:array, :string}`. Such types
now render as `%{array: :string}`.

## Compatibility

Every change is additive:

- No existing filter becomes internal.
- No pointer changes unless a caller uses `add_param_error/4`.
- `:schema` is optional.

There are two behaviour changes. Both turn crashes into defined results:

- An unmatched handler clause is now a 400 rather than a 500.
- Plans-spec param types change from a tuple to a map for composite types.
  The tuple form could not be encoded to JSON before.

## Release

The new public API (`internal:`, `public_filter_keys/0`, `add_param_error/4`,
param `:schema`) calls for a minor bump to **v0.15.0**. The CHANGELOG
`[Unreleased]` section lists the changes.

## Adopting it in James

- Mark the policy-scope and LiveView-only filters `internal: true`.
- Delete `James.ReaderFilters.eq_only/2` and the 21 wrappers, keeping the
  existing 400 tests as the regression check.
- Switch `James.Characters.Choices` to `add_param_error/4`, so errors point at
  `/meta/keys` and `/meta/dark_secret_ids`.
- Add `schema:` to the `choose-traits` and `choose-dark-secrets` params, then
  regenerate the agent package.
- Update `docs/api/hawk-gaps.md`.
