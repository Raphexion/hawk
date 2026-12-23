# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Breaking

Work through these in order when upgrading an app. Each says how to find the
affected code, what to change, and how to check it. An app that matches none of
the searches needs no changes.

#### 1. Hawk requires Ecto and Ecto SQL 3.11 or later

- **Find:** `grep -E '"(ecto|ecto_sql)":' mix.lock`
- **Change:** if either is older, `mix deps.update ecto ecto_sql`.
- **Check:** `mix deps.get && mix compile`.

#### 2. Roles with scoped reads must declare scoped writes

`mix hawk.validate` rejects `write(roles: [...])` for a role whose `read do` entry
has `scopes:`, because that role could write rows it cannot even read.

- **Find:** run `mix hawk.validate`; it fails with "write(roles: ...) lets roles
  with scoped reads write any row" and names the roles. It stops at the first
  policy, so repeat until it passes. `grep -rnE 'write\(roles' lib` lists the
  candidates.
- **Change:** replace the flat rule with a block. Start from the role's read
  scopes, and narrow them if the role may read more than it should change:

  ```elixir
  # Before
  read do
    role(:school_admin, scopes: [:school_id])
    role(:teacher, scopes: [:school_id])
  end

  write(roles: [:school_admin, :teacher])

  # After
  write do
    role(:school_admin, scopes: [:school_id])
    role(:teacher, scopes: [:school_id, :teacher_id])
  end
  ```

  Every scope must be a filter that the reader declares. Use
  `role(:name, :all)` only if that role really may write every row. If the reader
  is not the policy's sibling `Reader`, pass `use Hawk.Policy, reader: MyReader`.
  A filter that finds the row through its own table or its children cannot match
  a row that does not exist yet, so it denies creates; keep a handwritten
  `create?/1` for those.
- **Tests:** policy tests that call `create?/1` on an empty struct now need the
  scoped fields in the changeset, real ids, and a database. Tests that count
  queries see one more per scoped write.
- **Check:** `mix hawk.validate && mix test`. Add a test that the role cannot
  create, update or delete a row outside its scope.

#### 3. Validating a multi includes its delete steps

`Hawk.Multi.to_changesets/1`, and so two-phase action validation and dry-runs,
denies forbidden deletes. It raises when a delete step's writer has no
`change_delete/2`.

- **Find:** `grep -rnE 'to_changesets|build: ' lib`, then look for
  `Hawk.Multi.delete` in those multis whose writer defines `delete/2` by hand.
- **Change:** if the handwritten `delete/2` only authorizes and deletes, replace it
  with `delete(:default)`. Otherwise add `change_delete/2`, returning the
  changeset that `delete/2` would check, without deleting.
  Code that reads the returned map now also finds the delete steps in it.
- **Check:** a dry-run of the action succeeds for an allowed role and is denied for
  another.

#### 4. Plans run only what was reviewed

- **Find:** `grep -rnE 'Plans\.(run|preview|to_multi)|Hawk\.Plan\b' lib test`
- **Change:**
  - `Hawk.Plans.preview/2` returns `{:ok, %{results: results, fingerprint: fingerprint}}`
    instead of `{:ok, results}`. Store the fingerprint with the review.
  - `Hawk.Plans.run/2` is now `run/3`; pass that fingerprint. Handle
    `{:error, :approval, :effects_changed, results}` by previewing again and asking
    for a new review.
  - Ops are checked against `Hawk.Plans.Spec`. Attributes use external JSON:API
    names, and a related record is set with `relationships: %{teacher: id}`, not
    `attrs: %{teacher_id: id}`. Anything the spec does not offer fails with
    `{:error, :setup, {:invalid_op, step, message}, %{}}`.
  - An empty plan fails with `{:error, :setup, :empty_plan, %{}}`.
  - Code that turned the string keys of decoded JSON into atoms can go.
  - Regenerate stored manifests with `mix hawk.plans.spec`: resources that never
    allow writes no longer list write ops.
- **Check:** preview a plan, change a record it names, and confirm `run/3` refuses.

#### 5. JSON:API requests without an authority get a `401`

A controller or `hawk_query` route that is not `public: true` used to crash with a
`500` when `conn.assigns.hawk_authority` was missing.

- **Find:** pipelines that reach Hawk controllers without `Hawk.PhoenixAuth`,
  `Hawk.Authority.Plug`, `Hawk.Token.BearerPlug` or an equivalent plug. Those
  plugs always assign an authority or answer themselves, so most apps need no
  change.
- **Change:** add the plug, or declare `public: true` if visitors may use the
  endpoint. A visitor's own `401` handling stays in your plug: Hawk sends no
  `www-authenticate` header.
- **Check:** request the endpoint without credentials.

#### 6. LiveView fields can be blank for a filtered related record

A field such as `source: [:teacher, :name]` is now `nil` when the role can read
teachers but not this one, for example because it is soft-deleted. The page used to
crash. It still raises when the role can read no teachers at all.

- **Find:** `grep -rn 'source: \[' lib`, then the `format:` functions of those
  fields and templates that read the association directly, such as
  `course.teacher.name`.
- **Change:** handle `nil`, for example `course.teacher && course.teacher.name`.
  Delete any workaround that kept such rows out of the index.
- **Check:** soft-delete a related record and open the index.

#### 7. Invalid caller input raises `Hawk.InputError`

Readers, `Hawk.JsonApi.Request` and queries raised `ArgumentError` for bad client
values, and JSON:API controllers answered every `ArgumentError` with a `400`,
including one from a bug in your own code. Now only `Hawk.InputError` becomes a
`400`; any other exception reaches your application as a server error.

- **Find:** `grep -rn 'ArgumentError' lib test`. Look for:
  1. `rescue ArgumentError` around a Hawk reader, query or `Hawk.JsonApi.Request`
     call;
  2. `raise ArgumentError` that is meant to reach a client from a writer, an
     action, a query's `cast_params/1` or a reader's `scope/3`;
  3. `assert_raise ArgumentError` for bad filters, sorts, includes, page sizes and
     cursors.
- **Change:** (1) and (3) use `Hawk.InputError`. For (2), return a validation error
  from writers and actions (`Hawk.MutationContext.add_param_error/4`) and
  `{:error, Hawk.Error.bad_request("...")}` from `cast_params/1`; raise
  `Hawk.InputError` in a `scope/3`. A custom **filter** that raises
  `ArgumentError` needs no change: it still answers `400`.
- **Check:** `mix test`. Then watch error reports after deploying: a new `500` is a
  bug that used to be reported to the client as its own mistake.

#### 8. Writers check permission before custom validators

In a `create do` or `update do` block, the write policy and
`authorize_relationships/1` used to run after every other step. They now run just
before the first `validate` or `validate_changeset`, and once more if validators
changed any values. A caller who sends invalid values for a write they may not make
gets a denial (`403`) instead of validation errors (`422`).

- **Find:** `grep -rnE '^ +validate(_changeset)?\(' lib`, then in each block look for
  1. a validator that sets a field the policy or `authorize_relationships/1` needs,
     such as the owner;
  2. a `validate_required` for such a field placed after a validator.
- **Change:** for (1), set the field with `defaults/1` before `cast/1`, or keep it out
  of the caller's hands with a handwritten pipeline. For (2), move
  `validate_required` above the validators.
  Handwritten pipelines are not affected, but have the same leak if they call
  `MutationContext.validate_policy/2` after a validator that queries the database.
  Those written only to get this order can become `create do` and `update do` blocks.
- **Check:** `mix test`. For a writer that checks uniqueness, test that a caller
  without permission gets `:not_authorized` for a duplicate.

#### 9. Every app decides about tracing

Hawk now depends on `opentelemetry_api` and creates spans by default. They go nowhere
until the app installs an OpenTelemetry SDK.

- **Find:** `mix hawk.validate` fails with "decide whether this application is traced".
- **Change:** run `mix deps.get`, and add `config :hawk, :tracing, true` to
  `config/config.exs`. Traces include record ids, the caller's id and `*_id` scopes;
  to keep some out see "Privacy" in `Hawk.Telemetry`. To use the traces, follow
  "Tracing" in `guides/development.md`, including the span
  processor: without it, web server and Ecto spans contain login tokens, query
  strings and database error messages.
- **Check:** `mix hawk.validate && mix test`.

#### Also check: handwritten ownership rules

Nothing fails here, not even your tests, but the bug fixed in `owned_by:` (see
Security) is easy to have in your own policies: a caller can take over a record by
updating it to belong to themselves.

- **Find:** `grep -rn 'def update?' lib`. The bug is there if the function takes the
  owner or parent id only from the changeset (`get_field`, `fetch_field`), also when
  it then looks that parent up with `Repo.exists?`. Follow any helper it calls.
  It cannot be exploited while the writer's `update` never casts that id, but
  nothing then warns whoever adds the cast later.
- **Change:** if the function checks the same thing as the role's read scopes, replace
  all the handwritten `create?/1`, `update?/1`, `delete?/1`, `restore?/1` and
  `hard_delete?/1` with a `write do` block naming those scopes. `:system` may always
  write and readonly authorities never, so neither needs a rule. First compare the
  reader's filter with the old query: a filter may be stricter, for example by
  leaving out deleted owners. Otherwise keep the function and check the stored
  `context.model` as well. When both have the same parent, look it up only once.
- **Check:** for each resource, test that an outsider cannot update a record to point
  at their own parent, that an owner cannot give one away, and that a move within
  the caller's scope still works.

### Added

- Hawk traces JSON:API requests, reads, writes, actions and plans, with their
  duration, role, result and record ids, and why a write was refused. It emits
  `:telemetry` events (`Hawk.Telemetry`) and OpenTelemetry spans
  (`Hawk.OpenTelemetry`). Names and metadata may still change until an application
  has used them in production.
- Hawk traces LiveViews: `mount`, `handle_params` and every event become the parent
  span of the reads and writes they cause, such as `hawk.live MyAppWeb.CourseLive save`.
  Apps that are traced get this by updating, with nothing to change. Check that no
  `phx-click`, `phx-submit` or `JS.push` puts a value in the event's name, and remove
  `opentelemetry_phoenix`'s LiveView spans if you have them, or both appear.
- `use Hawk.Model, hide_from_traces: [...]` keeps a model's ids out of traces.
- Policies accept scoped write rules: `write do role(:teacher, scopes: [...]) end`
  uses the same reader filters as `read do`, including filters that join other
  tables. The row must be in scope both as stored and as the write would leave
  it. Forms and dry-runs give the same answer as a commit. Pass
  `use Hawk.Policy, reader: MyReader` when the reader is not a sibling.
- Resource facades expose `change_delete/2`, which reports whether a delete would
  be allowed without performing it.
- Plans accept ops decoded from JSON as they are, set relationships, and can
  restore or permanently delete soft-deleted records.
- Reader and `Hawk.Reader.FilterSet` filters accept `internal: true`. Internal
  filters work for policy scopes, queries and server code, but JSON:API
  requests reject them as unknown filter keys, and OpenAPI and the plans spec
  leave them out. Readers expose `public_filter_keys/0` and
  `internal_filter_keys/0` beside `filter_keys/0`.
- `Hawk.MutationContext.add_param_error/4` reports an action param error whose
  JSON:API `source.pointer` is `/meta/<param>`.
- Action params accept `:schema`, a map of OpenAPI keywords merged over the
  generated param schema (for example an `enum` for array items or
  `maxItems`). The plans spec includes it.

### Security

- Policy `owned_by:` checks the stored owner as well as the resulting one on
  every write except create. Previously a caller could take over another
  owner's record by setting the owner field to themselves in the same update.
- Validating a write the policy denies now returns an invalid changeset, with a
  `:base` error tagged `validation: :authorization`. JSON:API action dry-runs
  answer `403` instead of approving a create or update that commit would reject,
  and LiveView forms show the denial while editing.
- Writers refuse a forbidden write before running custom validators. Previously the
  validation errors could tell a caller about records they may not read, such as
  that a title is taken.
- A plan commits only if its effects match the ones that were previewed.
  Previously `Hawk.Plans.run/2` executed the plan as it was, even if the plan or
  the data had changed after the review.
- Plans check every op against the plans spec, as documented. Previously a plan
  could set fields that JSON:API does not expose.

### Fixed

- The plans spec lists only operations the resource offers: a `write(:never)`
  policy and an adapter's `operations/1` now restrict it, as they do routes.
- A plan step that runs a failing two-phase action returns
  `{:failed_step, step, reason}` instead of raising.
- Validation errors whose details contain a list, such as those of
  `Ecto.Changeset.unsafe_validate_unique/4` on several fields, no longer crash
  JSON:API responses and LiveView error maps. Code that rewrote such errors can go.
- Related-collection endpoints, such as `/courses/:id/grades`, page through the
  related reader itself. Rows with equal sort values no longer repeat or go
  missing between pages, and totals count by the resource's own identity.
- JSON:API controllers no longer report bugs in host code as a `400` carrying the
  exception's message, nor cast errors from queries outside the client's read.
- `filter[title][like]=true` searches for the text "true" instead of crashing.
- LiveView indexes and pages no longer crash when one row's related record is
  soft-deleted or out of the role's scope; the field is blank.
- Queries no longer emit a `next_cursor` that they then reject. They use numbered
  pages; follow `has_more` with `page[number]`.
- A JSON:API request without an authority answers `401` instead of crashing,
  unless the endpoint is public.
- Writer `cast` reports malformed `:binary_id` values as validation errors.
  Ecto accepts any string for them, so they used to fail in the database query.
- `Hawk.JsonApiControllerCase` predicts create access from the request it sends
  instead of an empty record, and inserts samples before predicting update and
  delete access.
- A failed step in a two-phase action answers `403`, `422` or a sanitized `500`
  over JSON:API instead of crashing. Validation errors use the same
  `/data/<step>/<field>` pointers as a dry-run. LiveView shows the step's own
  error messages instead of an inspected internal term.
- Reader cursors preserve nullable sort values and explicit NULL ordering,
  including ties between NULL values, so following a cursor does not skip rows.
- JSON:API returns a sanitized `400` for invalid typed filter operands,
  including UUID, boolean, and custom date filters, instead of allowing Ecto
  query cast errors to escape as server errors.
- Relationship-linkage and related-resource endpoints reject `page[after]`
  with `400` and direct clients to `page[number]`, instead of silently ignoring
  the cursor.
- Member GETs honor `include` for both UUIDs and short IDs, applying related
  reader policies, nested includes, visibility rules, and sparse fieldsets.
  A `show/2` override that added this in your controllers can go.
- Collection GETs and to-one related-resource endpoints load relationships
  omitted from the parent's sparse fieldset when they are included or
  requested, instead of silently returning no related resource.
- Reader `:schema` and writer `:model` options continue to accept module
  attributes and expressions. Export dependency tracking now uses the evaluated
  module, avoiding compilation errors for these declarations.
- Hawk's macros no longer make every module they name a compile-time
  dependency. `belongs_to ..., resource:` (and `:policy`/`:reader`),
  `use Hawk.Resource`, `Hawk.Reader.Resource`, `Hawk.Writer.Resource`,
  `Hawk.JsonApi.Controller`, `Hawk.LiveView` and `Hawk.LiveView.Page` now
  reference those modules at runtime. Where a macro reads a module while
  compiling (to validate a schema or a facade), it `require`s it, an export
  dependency that is not transitive. Because models point at each other's
  resources, editing one resource used to recompile every resource, reader,
  writer and controller in an app; in one app a single edit dropped from 82
  recompiled files to 10. JSON:API controllers now ask the facade for its model
  and reader per request instead of compiling them in.
- A custom filter handler with no clause for the requested operator or value
  now answers `400` naming the filter and operator, instead of crashing with a
  `500`, including handlers returned as local or remote function captures.
  Clause errors raised in helpers or nested callbacks still propagate.
- The plans spec (`mix hawk.plans.spec`) no longer fails to encode actions with
  composite param types such as `{:array, :string}`; they render as
  `%{array: :string}`.

## [0.14.1] - 2026-12-17

### Fixed

- Routers using `hawk_json_api/3`, `hawk_json_api_registry/2`, or
  `hawk_json_api_alias/3` now recompile when a resource's JSON:API adapter
  changes, so edits such as `operations/1` or `type/1` reach the routes without
  a forced rebuild.

### Changed

- Routers now raise at compile time when a resource's JSON:API adapter module is
  missing, instead of generating routes from default metadata. Declare
  `json_api: false` for resources without an adapter.

## [0.14.0] - 2026-12-03

### Breaking

- `Hawk.Authority.new/3` rejects the reserved roles `:public` and `:system`. Use
  `Hawk.Authority.public/1` and `Hawk.Authority.system/1`, which also set the
  `public?`/`system?` flags policies rely on.
- `Hawk.PhoenixAuth.authority_from_scope/2` requires a `:roles` allow-list, like
  `Hawk.Token.JWT`. A signed-in user whose role is missing or not on the list
  raises `Hawk.PhoenixAuth.UnknownRoleError` (rendered as 403) instead of being
  given visitor access or crashing. Role names are no longer converted to new
  atoms, and a stored role of `"system"` no longer grants `Hawk.Authority.system/1`.
- `:roles` allow-lists for `Hawk.PhoenixAuth` and `Hawk.Token.JWT` cannot include
  the reserved `:public` or `:system` roles.
- `read(:all)` no longer means "every role, including anonymous visitors". It
  grants the roles the application lists once in
  `config :hawk, :read_all, [...]`, and policies using it fail to compile
  until that list exists. Visitors read only when the list includes `:public`;
  roles that are not listed get no rows. `mix hawk.gen.resource` reminds you to
  define the list.

### Changed

- Shortened the README around one complete resource example. Detailed reference
  material now lives in linked topic guides, also included in generated docs.
- Isolated JSON:API relationship endpoints in an internal controller module,
  preserving existing entrypoints, authorization, pagination, and responses.
- Isolated JSON:API custom-action dispatch and dry-run rendering from the main
  controller, keeping domain action execution and HTTP response behavior unchanged.
- Extracted OpenAPI query/path parameter generation into an internal module,
  without changing generated specifications.
- Separated OpenAPI resource and document schemas from specification/operation
  assembly, preserving generated schemas and component references.

### Fixed

- OpenAPI relationship path enums and relationship document unions are now
  ordered by relationship name, so generated specifications are stable across
  builds.

## [0.13.2] - 2026-12-02

### Added

- To-one relationship `nullable: false` declarations reject explicit null request
  linkage and document non-null write linkage independently of requiredness.
  Omitted PATCH relationships remain unchanged, and read linkage remains nullable
  for policy-filtered relationships.
- OpenAPI included-resource schemas describe declared resource types using typed
  alternatives that honor the selected presentation. An unknown-type-only fallback
  preserves undeclared includes without allowing known types to bypass their schemas.
  Sparse fieldsets and policy projections remain supported without association crawling.
- Compound-document contract tests validate rendered JSON:API responses against
  generated OpenAPI schemas using the test-only JSV dependency. Coverage includes
  invalid known types, the unknown-type fallback, sparse fieldsets, renamed
  relationships, and nullable read linkage.

### Fixed

- JSON:API requests reject empty include path segments with a 400 response
  instead of crashing or silently accepting malformed paths.
- Writer defaults preserve supplied string-keyed attributes, including false and
  null values, without evaluating unused defaults.
- JWT verification rejects future or malformed optional `nbf` claims before
  invoking the authority builder.
- OpenAPI page-size schemas now expose per-reader defaults and maximum sizes,
  matching runtime callbacks and omitting explicitly unconfigured values.

## [0.13.1] - 2026-11-16

### Fixed

- OpenAPI read-ID patterns now reject trailing newlines, matching request
  validation. The end assertion uses JSON Schema-compatible ECMA regex syntax.

## [0.13.0] - 2026-11-16

### Added

- JSON:API adapters can declare supported route actions with `operations/1`.
  Routing and OpenAPI share this allowlist; authorization policies remain
  independent. `name/1` supplies a singular external label for summaries.
- OpenAPI info accepts host-owned `:description` and `:contact` metadata,
  including through `Hawk.OpenApi.Controller`.

- `Hawk.JsonApi.Registry` shares resource/controller declarations between
  `hawk_json_api_registry/2` routes and `Hawk.OpenApi.spec/2`.

- JSON:API fields accept `schema:` overrides for OpenAPI constraints, including
  enums, bounds, nested properties, and object additional properties.

- **Composed LiveView refresh coordination.** Added the optional
  `Hawk.LiveView.Composed` helper for subscribing to resources declared by a
  `Hawk.LiveView.Page` and re-reading the affected record, collection, or
  paginated result through the current authority. Refresh results remain
  application-owned so host applications control assigns and LiveView
  streams; paginated page specs now retain their page metadata on composed
  pages.
- JSON:API attributes accept `nullable: true` to document JSON null values in
  OpenAPI schemas independently of request-level requiredness.
- **Composable Ecto reader sources.** Readers can declare an arity-1
  `source_query` callback that returns a map projection, letting Hawk apply
  policies, filters, sorting, pagination, and counts without a physical table
  or view for the read model. Results load into the declared schema, and
  source-backed readers require `write(:never)`. Their own preloads use related
  readers; using one as an incoming association preload remains unsupported.

### Changed

- OpenAPI common errors and ID/include parameters now use reusable component
  references by default. Consumers inspecting spec maps must resolve `$ref`.
- OpenAPI schema examples use JSON Schema `examples` arrays instead of the
  deprecated `example` keyword; adapter `example:` declarations are unchanged.
- Every OpenAPI operation has a description and tag, with neutral defaults.

### Fixed

- OpenAPI read-ID schemas express UUID/eight-hex-prefix alternatives. Summaries
  no longer guess singular names by trimming external type suffixes. Error and
  include documentation no longer leaks framework or example-domain wording.

- Mutation responses emit resource and relationship links without preloading
  collections, and apply the request authority’s field visibility rules.

- Resources without custom or lifecycle actions no longer emit empty action
  dispatcher routes. Routers track changes to action modules.

- OpenAPI write documents require attribute and relationship containers when
  they contain fields required for that operation. Required fields are limited
  to writable fields; create-only requirements keep PATCH documents partial.

- OpenAPI include parameters now describe comma-separated relationship paths
  without a finite enum or depth limit, including on resource show operations.
- OpenAPI maps Ecto map and array fields to structured schemas and adds date
  and date-time formats for date and UTC timestamp fields.
- Generated OpenAPI operations with declared authentication security now
  document JSON:API `401` responses for missing or invalid credentials.
- OpenAPI relationship types now follow the selected JSON:API presentation,
  including request linkage and related-resource response schemas.
- Source query results now load adapter values using the declared schema types
  across ordinary and counted reads, including standard `:binary_id` UUIDs.
- Source reader contract validation now handles declared sort keys correctly.

## [0.12.0] - 2026-10-11

### Added

- **Authentication hooks.** JWT verification accepts an `:authority_builder`
  callback to map verified claims into application-specific identities and
  scopes. The Bearer Plug accepts an `:on_verified` callback to assign additional
  request context after successful authentication.
- **Native JSON:API hard-delete actions.** Soft-deletable resources now expose
  a policy-gated `POST /:resource/:id/-actions/hard-delete` lifecycle action,
  documented in OpenAPI and generated plans. The `hard-delete` action name is
  reserved for this lifecycle behavior.
- **Delete relationship authorization.** Writers can declare `delete do` blocks
  containing `authorize_relationships/1` steps. References share one SQL query
  after the delete policy passes. Blocks enable ordinary hard deletion or combine
  with `soft_delete/1` in either order, applying the same relationship checks to
  explicit `hard_delete/2`. Restore retains its separate policy. Existing delete
  declarations without a block remain compatible.
- **Writer relationship authorization.** Added `authorize_relationships/1`
  for create and update pipelines. Checks all non-nil belongs-to references in
  one SQL query through related readers, reusing their read policies, lifecycle
  filters, and resource scopes. Supports explicit reader overrides and checks
  effective foreign keys on updates, including unchanged references. Runs after
  write-policy validation; denied writes and invalid input perform no reference
  query. Inaccessible references return authorization errors and invalidate form
  changesets. Rejects malformed identifiers and readers configured for a
  different schema or repository. Foreign-key constraints remain necessary.
- Reader `schema/0` metadata exposes the configured Ecto schema for validating
  relationship reader compatibility.

### Changed

- **Read-only JSON:API resources.** Resources declaring `write(:never)` now omit
  create, update, delete, and action routes from generated routers and OpenAPI.
  Role-scoped write policies retain those routes. Policy changes recompile
  consuming routers, including during Phoenix development reloads.

### Fixed

- JWT verification now rejects roles outside the configured allowlist instead
  of accepting them as a `nil` authority role.
- OpenAPI create and update request schemas now sort required attribute and
  relationship names, producing stable output regardless of map iteration order.

## [0.11.0] - 2026-09-16

### Added

- **Bearer access-token authentication.** Added a configurable Bearer Plug,
  JWT verifier, and verifier behaviour for mapping signed access tokens to
  `Hawk.Authority` values with strict issuer, audience, expiry, issued-at, and
  role-allowlist checks. Authorization headers now accept case-insensitive
  Bearer schemes while rejecting blank or malformed tokens before verification.
- **Native JSON:API restore actions.** Soft-deletable resources now expose a
  policy-gated `POST /:resource/:id/-actions/restore` action that locates
  deleted records, delegates to the existing `restore/2` writer operation, and
  is documented in OpenAPI and generated plans. The `restore` action name is
  reserved for this lifecycle behavior.

### Fixed

- Compile-time validation now silently defers checks for unavailable resource
  and Query modules, and always defers transitive nested Reader checks so a
  development reload cannot validate a stale Reader BEAM.
  `mix compile --warnings-as-errors` therefore remains compatible with parallel
  compilation, while `mix hawk.validate` continues to enforce the complete,
  order-independent contract.

## [0.10.0] - 2026-09-08

### Added

- **First-class soft-delete lifecycles.** Readers can declare
  `soft_delete/2` to exclude deleted rows by default while supporting explicit
  `deleted: :include` and `deleted: :only` views without weakening policy or
  forced filters. Opted-in modes are accepted through the JSON:API
  `filter[deleted]` parameter and documented automatically in OpenAPI. Writers
  can declare `soft_delete/1` to generate timestamping `delete/2`, reversible
  `restore/2`, and explicit `hard_delete/2` operations, with independently
  configurable restore and hard-delete policy roles.

## [0.9.0] - 2026-09-03

### Added

- **Policy-safe resource Queries.** Applications can declare read-only
  `Hawk.Query` modules backed by a source resource, with their own policy,
  declared filter mapping, constrained rank ordering, generated JSON:API GET
  routes via `hawk_query/3`, Query-owned `query[...]` parameters, and optional
  transaction-local `prepare/3` setup before source page execution.
- **Parameter-backed Query filters.** `Hawk.Query.query_param/2` can declare
  required `query[...]` inputs and map present values directly into source
  Reader filters, keeping derived-read parameters on the Query instead of in
  source Reader glue. `hawk_query/3` also tolerates normal router/query compile
  order and leaves strict validation to runtime and `mix hawk.validate` when the
  Query module is not available yet.
- **Query-owned source rank scopes.** `Hawk.Query.rank/2` can select a named
  source Reader `rank_scope`, giving derived reads their own ordering contract
  without exposing that order as a public source sort or running it for ordinary
  source resource reads. Rank scopes receive the Query's cast params and request
  opts so parameter-backed ranking does not need transaction-local side channels.
- **Unmapped Query params.** `query_param/2` accepts `source_filter: false` for
  declared params that are required/cast by the Query and consumed by
  `prepare/3` or a source rank scope without also becoming a source Reader
  filter.
- Reader pages requested with `page[total]=true` now return the exact distinct-root
  total through the same bounded SQL query instead of repeating the authorized
  filter as a second count query.
- Added explicit object-valued custom Reader filters. `filter ..., value: :object`
  preserves declared structured JSON:API filter values for application-owned
  validation while ordinary scalar/operator filters retain their strict parsing
  behavior.

## [0.8.0] - 2026-08-30

### Added

- **Efficient Reader continuation metadata.** Reader pages and JSON:API
  collections fetch one look-ahead row and expose `has_more` plus an opaque
  forward `page[after]` cursor without requiring an exact count. Effective sorts
  append the resource identity as a deterministic tie-breaker.
- **Bounded and sparse relationship preloads.** Direct `has_many` declarations
  accept an explicit per-parent `limit:` implemented with a partitioned window,
  while JSON:API sparse fieldsets narrow included-resource preload projections.
- **Composable Reader filter sets.** Resource-specific `Hawk.Reader.FilterSet`
  modules group filters with their attach rules and helpers, compose dynamically
  through `import_filters/1`, and expose `apply_to/2` for focused query tests.
  Imported declarations retain the Reader's JSON:API/OpenAPI metadata contract,
  reject schema mismatches and duplicate keys or joins, and remain compatible
  with Phoenix development code reloading.

### Changed

- **Root-correct Reader counts.** Counts operate on distinct declared resource
  identities, so filter/scope joins cannot inflate `page[total]`; attachments
  can declare `multiplies_roots: true` as explicit cardinality metadata.
- **OR-safe Reader attachments.** Reader and filter-set `attach` declarations
  now default to non-root-preserving and reject boolean filters where applying
  an attachment before the predicate could silently remove results from another
  satisfiable `OR` path. Applications can mark genuinely root-preserving query
  transformations with `preserves_roots: true`; attach options are validated at
  compile time.

- **GitHub-first installation guidance.** The README now documents installing
  Hawk from the tagged GitHub dependency while the package remains unpublished
  on Hex.

### Fixed

- **Overlapping policy and caller filters.** Combining filters preserves
  differing predicates for the same root field as an explicit boolean `AND`
  instead of collapsing them to `:none`. This keeps valid policy narrowing such
  as `country in ["DK", "NO"]` plus caller `country == "DK"` satisfiable, while
  still letting the query compiler and database evaluate genuinely impossible
  combinations.
- **Macro-generated reader Dialyzer noise.** Generated Reader and Resource
  facade delegates suppress false-positive Dialyzer warnings caused by dynamic
  resource config maps, restoring a green CI signal without changing runtime
  behavior.

## [0.7.0] - 2026-08-09

### Added

- **Indexed coordinate near filters.** Readers can declare an opt-in PostGIS
  coordinate filter with `type: :coordinates` and a required maximum radius.
  Resource and nested JSON:API `near` filters validate WGS84 latitude/longitude
  plus `radius_meters`, then compile to `ST_DWithin` without casting the indexed
  `geography(Point, 4326)` column. OpenAPI describes the field contract and
  maximum; malformed requests return `400`. GeoPostGIS remains optional for
  applications that do not use coordinate filters.

### Changed

- **Typed integer filters.** A declared direct integer Reader filter accepts
  equality/list operators plus `lt`, `lte`, `gt`, and `gte`. Hawk casts integer
  operands before query construction for both resource and JSON:API callers,
  rejects text operators on integer fields, and returns a JSON:API `400` for
  invalid integer values instead of allowing an `Ecto.Query.CastError` to escape.
  OpenAPI descriptions identify integer filter fields and their operator set.

## [0.6.0] - 2026-08-04

### Changed

- **Actions are explicitly trusted application code.** Hawk passes authority to
  action handlers but does not enforce their implementation. Protected reads
  and writes must go through policy-aware Readers and Writers; direct Repo calls
  and other side effects are outside Hawk's authorization guarantees.

### Fixed

- **OpenAPI content-negotiation responses.** Every generated operation documents
  the `406` and `415` JSON:API error documents returned by controller media-type
  negotiation.

- **Required OpenAPI relationship linkage.** Write relationship objects require
  `data`; non-null to-one and every to-many resource identifier require `type`
  and `id`, while to-one linkage explicitly permits `null`.

- **Complete OpenAPI success-document shapes.** Generated schemas describe
  top-level and resource/relationship links, compound-document `included`, and
  pagination `meta.page` using reusable JSON:API components.

- **Required OpenAPI response members.** Generated response schemas require
  top-level `data`, resource `type`/`id`, and error-document `errors`, matching
  the JSON:API documents Hawk emits and producing non-optional client types.

- **JSON:API include aliases.** Runtime include parsing resolves external
  relationship names declared with `source:` at every path segment, matching
  the values generated in OpenAPI.

- **JSON:API action request documents.** Custom actions require a top-level
  `meta` object at runtime and in OpenAPI, including actions with no declared
  parameters; missing or non-object `meta` returns `400`.

- **JSON:API query-parameter names.** Unknown bare lowercase parameter names
  reserved by JSON:API now return `400`; implementation-specific names with a
  non-letter separator remain available to host applications.

- **JSON:API relationship endpoint semantics.** Unknown relationship names on
  linkage and related-resource URLs return `404` instead of being treated as
  malformed query input with `400`.

- **JSON:API multi-field sorting.** Collection requests accept ordered,
  comma-separated sort fields such as `sort=title,-id`; OpenAPI documents the
  syntax and allowed Reader fields without restricting the value to one field.

- **JSON:API compound-document uniqueness.** Cyclic include paths no longer
  repeat a primary resource in `included`.

- **JSON:API media negotiation.** Controllers emit the exact
  `application/vnd.api+json` media type without the forbidden `charset`
  parameter, reject unsupported request media types/parameters with `415`, and
  return `406` when `Accept` does not allow a JSON:API response.

- **Consistent controller authority lookup.** JSON:API controllers read the
  `:hawk_authority` assign produced by `Hawk.Authority.Plug`,
  `Hawk.Authority.Session`, and `Hawk.PhoenixAuth`.

- **Atomic multis and transaction-safe broadcasts.** Failed `Hawk.Multi` steps
  now roll back prior writes. A Multi supports one Repo and rejects resource
  steps backed by a different Repo before execution. PubSub events are deferred
  until the transaction owned by the Multi commits and discarded for failed
  multis and plan previews. Direct broadcasting Writers and broadcasting Multis
  invoked inside an unmanaged caller transaction are rejected rather than
  publishing prematurely or silently dropping events.

- **Ownership checks preserve explicit `nil` changes.** Clearing an `owned_by`
  field no longer falls back to the model's previous value during authorization.

- **Server-owned LiveView delete authority.** Generated delete events now resolve
  authority from socket assigns instead of accepting it in browser parameters,
  and index refreshes retain caller-supplied reader options.

- **Stricter JSON:API request handling.** Malformed query-parameter shapes return
  `400` documents instead of escaping as function-clause errors. Update documents
  require matching `type` and `id` members, and unloaded to-many relationships
  omit linkage rather than claiming to be empty.

- **Accurate OpenAPI contracts.** Write schemas declare required identity members,
  relationship endpoints describe target cardinality, and host applications can
  define `components.securitySchemes` through `:security_schemes`.

- **Hex package metadata.** The package now includes the required description.

- **Clearer LiveView source-path preload errors.**
  Hawk now validates declared LiveView `source:` paths after loading records and
  raises a targeted error when a required association is still unloaded or was
  filtered out by the associated resource policy.

- **No more stale-bake of sibling metadata in generated consumers.**
  `Hawk.LiveView` helpers now pass the resource facade and resolve
  `__hawk_live_view__/0` at runtime; `Hawk.Resource.action/4` resolves
  `Actions.__hawk_actions__/0` at runtime through `Hawk.Actions.dispatch/5`.
  Facades no longer generate one public function per action, and JSON:API
  controllers expose a stable `hawk_action/2` entrypoint that returns not found when
  no matching action exists. See the "Compile-time contracts and runtime
  lookup" section in the README.

### Added

- **Real-time updates via `Hawk.PubSub`.** A writer declaring `:pubsub`
  (the host application's `Phoenix.PubSub`) broadcasts a `Hawk.PubSub.Event`
  on every successful `create`/`update`/`delete`, fired after the write's
  transaction commits. The event carries the resource, operation, and identity
  value — not the model — so each subscriber re-queries through its own
  authority and the read policy is never bypassed. The optional `:topics` opt
  accepts a `Hawk.PubSub.TopicStrategy` (defaulting to
  `Hawk.PubSub.DefaultTopics`) so host applications can scope topics per-tenant
  for isolation. `Hawk.LiveView.subscribe/2` reads `:pubsub` and the topic
  strategy from the resource and subscribes the LiveView process (routing,
  not authorization); `Hawk.LiveView.refresh/3` re-runs the current index or
  show screen through the socket's authority. Resources without `:pubsub`
  never broadcast. See the "Real-time updates" section in the README.

- **Two-phase Actions.** An action declaring `build: true` (or `build: :fn`)
  opts into a validate-without-commit phase: write a single `build_<handler>/3`
  that returns a `Hawk.Multi` of facade-call steps, and Hawk generates
  `<handler>_change/3` (validate) and `<handler>_run/3` (commit) as projections
  of it, so the two phases cannot drift. `Hawk.Actions.dispatch/5` routes a
  two-phase action's commit to `<handler>_run/3`. Run-only actions (no `build:`)
  keep their hand-written handler and have no validate phase.

- **`Hawk.Multi.to_changesets/1`.** Validates a multi's `:create`/`:update`
  steps through the facade `change_*` functions without committing, returning a
  map of step name to changeset. `:action`/`:run` steps raise — a multi using
  them is run-only and cannot be live-validated.

- **JSON:API action dry-run.** `POST /-actions/:action` with `dry-run: true`
  validates a two-phase action and returns a JSON:API error document without
  committing. Run-only actions reject dry-run with `400`.

- **LiveView `hawk_validate_action/6` / `hawk_action/6`.** Drive an action
  from a LiveView form: live validation through the action's `change` phase,
  commit through `run`, with `on_success` receiving the full results map.

- **LiveView `source:` path preloads.** `column`/`field` (index and show)
  accept a `source:` path (e.g. `[:teacher, :name]`) reaching an association.
  The LiveView adapter declares the shape; the reader owns loading; `mix
  hawk.validate` enforces every path association is a declared reader preload
  (symmetric to the JSON:API relationship ⊆ reader-preload check).
  `assign_index`/`assign_show` derive preloads from the adapter; the runtime
  `preloads:` opt is rejected. Form fields do not accept paths — they bind to
  root-model attrs the writer casts.

## [0.5.0] - 2026-07-30

### Changed

- The writer is now a required sibling for every `Hawk.Resource`. `writer: false`
  is no longer supported; gate writes with `write(:never)` in the policy
  instead of omitting the writer. The `:capabilities` map now reports only the
  optional adapters (`json_api`, `live_view`, `actions`) — the reader and
  writer are always present, so they have no capability flag.
- `Hawk.Plans.run/3` is now `Hawk.Plans.run/2`. The repo is resolved from the
  ops' resource readers, and a plan batch raises if its ops span more than one
  repo, since a single Ecto transaction cannot roll back a write through
  another repo. A reader that exposes no `repo/0` is also rejected.
- Reader sorting is a first-class `:sort` option — a keyword list of
  `{dir, column}` (the same shape Ecto `order_by` takes) — rather than riding
  inside `:page` as `column`/`dir`. Passing `:column`, `:dir`, or `:cursor` in
  `:page` now raises instead of being silently dropped.
- JSON:API controllers no longer accept a `:model` opt; the backing model is
  resolved from the resource facade. `Hawk.OpenApi.spec/2` takes `Hawk.Resource`
  facades; `Hawk.OpenApi.Controller` passes `:title`, `:version`, `:path_prefix`,
  `:license`, `:servers`, and `:security` straight through.
- The OpenAPI controller serves the spec as `application/json` instead of
  `application/vnd.api+json` (an OpenAPI document is JSON, not a JSON:API
  resource).
- `Hawk.Actions` is documented as an orchestration layer above `Reader` and
  `Writer`: compose reads and writes through the resource reader and writer,
  passing the caller's authority straight through. There is no separate
  action-level policy — authorization comes from the layer below (`read_filter/1`
  scopes reads, `create?/update?/delete?` gate writes).

### Added

- OpenAPI: `:servers` and `:security` options on `Hawk.OpenApi.spec/2` and the
  controller.
- OpenAPI documents `page[number]`, `filter`, and sparse-fieldset `fields`
  query parameters, with declared filter keys and supported operators listed
  in the description.

### Fixed

- Corrected how the resource `Reader` is found in plan specs.

## [0.4.0] - 2026-07-29

Initial tracked release. Adds the MIT License and Hex package metadata
(`licenses`, `links`, `files`) in `mix.exs`. Earlier 0.x versions are
untracked history.

[Unreleased]: https://github.com/Raphexion/hawk/compare/v0.14.1...HEAD
[0.14.1]: https://github.com/Raphexion/hawk/compare/v0.14.0...v0.14.1
[0.14.0]: https://github.com/Raphexion/hawk/compare/v0.13.2...v0.14.0
[0.13.2]: https://github.com/Raphexion/hawk/compare/v0.13.1...v0.13.2
[0.13.1]: https://github.com/Raphexion/hawk/compare/v0.13.0...v0.13.1
[0.13.0]: https://github.com/Raphexion/hawk/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/Raphexion/hawk/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/Raphexion/hawk/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/Raphexion/hawk/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/Raphexion/hawk/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/Raphexion/hawk/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/Raphexion/hawk/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/Raphexion/hawk/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/Raphexion/hawk/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/Raphexion/hawk/releases/tag/v0.4.0
