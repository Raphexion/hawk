# Resources

[Back to Hawk](../README.md#guides)

## Golden path

A Hawk resource facade ties the resource parts together and follows convention by default:

```elixir
defmodule MyApp.Courses do
  use Hawk.Resource, model: MyApp.Course
end
```

By convention Hawk expects sibling modules such as `MyApp.Courses.Reader`,
`MyApp.Courses.Policy`, `MyApp.Courses.Writer`, `MyApp.Courses.JsonApi`, and
`MyApp.Courses.LiveView`. A *missing* conventional module is silently deferred
at compile time (so a facade can compile before its siblings during incremental
edits, code generation, or parallel compilation), while a *present but
malformed* module still fails fast. Run `mix hawk.validate` as the
authoritative, order-independent gate once the whole resource set is written —
it validates every discovered Hawk resource in strict mode (missing siblings
raise) plus the full adapter contract.
Intentional absence is explicit and disables the corresponding adapter entrypoint:

```elixir
defmodule MyApp.CourseSummaries do
  use Hawk.Resource,
    model: MyApp.CourseSummary,
    json_api: false,
    live_view: false
end
```

The facade generates public reader/writer functions plus `action/4`, and exposes
resource introspection through `__hawk_resource__/1`. For JSON:API-enabled resources,
`json_api_select_fields/2` returns the schema-field projection Hawk will use for a
role and sparse fieldset, giving tests a side-effect-free way to assert visibility
without attaching global repo telemetry. JSON:API rendering discovers
sibling adapter metadata from related models' resource facades, so each resource
has a single source of JSON:API truth. JSON:API controllers generate a stable
`hawk_action/2` entrypoint; at runtime it returns not found when no matching
action module or action exists. Read actions are always available, create/update/delete
are always generated (the writer is a required sibling), and writes are gated by
the policy, not by the controller shape. It also validates adapter contracts
at compile time; JSON:API adapter `source:` entries must point at real model
fields or associations, writable fields must be declared, and LiveView fields /
filters must reference real model fields and declared reader filters.

A Hawk resource has four small modules plus Phoenix-facing helpers:

- `Model` declares the Ecto schema and association resource metadata.
- `Policy` declares who can read/write.
- `Reader` owns filtering, sorting, pagination, and policy-aware preloads; cohesive filter groups may live in `Hawk.Reader.FilterSet` modules.
- `Writer` owns validation and mutations.
- `Actions` is optional and declares imperative JSON:API custom actions under `/-actions/`.
- JSON:API, OpenAPI, LiveView, and Plans helpers are generated from those declarations.

## Model

The model declares the Ecto schema and association resource metadata. The
external JSON:API shape lives in the sibling adapter, not on the model.

```elixir
defmodule MyApp.Course do
  use Hawk.Model

  model "courses" do
    field(:title, :string)
    belongs_to(:school, MyApp.School)
    belongs_to(:teacher, MyApp.Teacher)
    has_many(:grades, MyApp.Grade)
  end
end
```

Association resource metadata (`:policy`, `:reader`, `:resource` opts on
`belongs_to`/`has_many`/`many_to_many`) is still declared at the association
site so Hawk readers preload through the associated resource reader instead
of duplicating preload query logic.

## Resource identity

Hawk assumes a resource's JSON:API `id` and member-lookup key is the model's
`:id` by default. Resources whose backing table has no `:id` — a database
view keyed by another column, a projection, a summary — declare a different
identity instead of working around the assumption in every adapter:

```elixir
defmodule MyApp.CourseGradeSummaries do
  use Hawk.Resource,
    model: MyApp.CourseGradeSummary,
    identity: :course_id
end
```

Drop the surrogate primary key on the model with `primary_key: false`:

```elixir
defmodule MyApp.CourseGradeSummary do
  use Hawk.Model

  model "course_grade_summaries", primary_key: false do
    field(:course_id, :binary_id)
    field(:grade_count, :integer)
    field(:average_score, :float)
  end
end
```

The declared identity drives the JSON:API `id` rendered by `Document`, the
member-lookup filter and short-id UUID range in the controller, and the
LiveView `assign_show`/delete lookup key — so a view-backed resource stops
forcing every adapter to special-case `:id`. Identity is a single field today
(composite keys are a future extension); the field must exist on the model,
enforced at compile time.

Hawk enforces that the identity field *exists* on the model, but uniqueness,
non-nullability, and a UUID index on it are the resource author's
responsibility — the same trust model Hawk already uses for the default `:id`
(primary key). Declare `identity:` on a column that is actually a stable
member key: a non-unique identity makes `show` ambiguous (the reader's `one`
raises on multiple matches), and a non-indexed identity makes the short-id
range query scan. Resources that cannot offer a unique member key should keep
the surrogate `:id`.

`belongs_to` relationship linkage is rendered from the foreign key value, so the
related resource's declared identity must equal the association's `related_key`
(the default `:id`). The common cases satisfy this: a belongs_to to a default
`:id` resource, or to a declared-identity resource whose foreign key is named
after the identity (e.g. `course_id` → a `CourseRosters` resource with
`identity: :course_id`). Divergence fails at compile time with a clear message,
because Hawk renders JSON:API relationship linkage as pure data and cannot load
the related record to read a non-FK identity — model such relationships as an
explicit writer/action workflow instead.

## Policy

```elixir
defmodule MyApp.Courses.Policy do
  use Hawk.Policy

  read do
    role(:system, :all)
    role(:public, :all)
    role(:school_admin, scopes: [:school_id])
    role(:teacher, scopes: [:school_id, :teacher_id])
  end

  write do
    role(:school_admin, scopes: [:school_id])
  end
end
```

`public` is the anonymous visitor: readonly, not system access, and still
subject to the resource policy. It matches only visitors. Signed-in roles do not
inherit it, so in this example a teacher sees only their own courses even
though a visitor sees every course. That is intentional: a visitor browses the
catalogue, while a signed-in user works within the courses that are theirs.
Grant each role the view it should work with.

`read(:all)` grants every role the application lists once in
`config :hawk, :read_all, [...]`. See
[choosing an access strategy](authentication.md#choosing-an-access-strategy).

Policies expose their declarations for contract validation, so
`ResourceContract` can catch scoped policy filters that are not declared by the
reader.

### Write scopes

`write do` takes the same `role/2` entries as `read do`, and scopes name the same
reader filters. A rule that reaches its owner through another table works for
writes too: if `:teacher_id` is a custom filter on `Grades.Reader` that joins the
course, this lets teachers grade only in courses they teach:

```elixir
write do
  role(:principal, :all)
  role(:school_admin, scopes: [:school_id])
  role(:teacher, scopes: [:school_id, :teacher_id])
end
```

The row must be in scope both as it is stored and as the write would leave it. A
teacher can neither edit a colleague's grade, nor take it over, nor move their
own grade to a colleague's course. A create checks the new row; a delete checks
the stored one.

Reads and writes are declared separately because people can often read more than
they may change. Declare the scopes for both.

Things to know:

- Hawk asks the database before writing, with one query for each check, so form
  validation and dry-runs agree with a commit. Roles with `:all` cost no query.
- A new row is not in its table yet. A filter that finds the row through its own
  table or its children cannot match on create, so it denies the create.
- The check covers the row, not the records it points at. Use
  [`authorize_relationships`](#authorizing-writer-relationships) for those.
- The check does not lock related rows. Keep database constraints for guarantees
  that must hold under concurrent writes. Hawk cannot lock a row before the validators
  run either. A writer that needs this can pass its own module as `repo:`, which locks
  and then validates again; those queries then run twice.
- `write(roles: [...])` lets each role write every row. `mix hawk.validate`
  rejects it for a role whose reads are scoped. If that is intended, say so with
  `role(:name, :all)` in a block.
- Narrow lifecycle operations before the block:
  `write restore_roles: [:principal], hard_delete_roles: [:principal] do`.

For simple ownership-based writes, `owned_by:` requires model/changeset fields to
match authority scopes, without a query:

```elixir
write(roles: [:teacher], owned_by: [teacher_id: :teacher_id])
```

On update, delete, restore and hard delete, both the stored and the resulting
value must match. A teacher can neither claim another teacher's record nor hand
over their own.

Policy matrix tests can use `Hawk.Policy.Assertions` to keep role coverage
compact:

```elixir
import Hawk.Policy.Assertions

assert_read_matrix(MyApp.Courses.Policy, [
  {Hawk.Authority.system(), :all},
  {Hawk.Authority.new(:teacher, 12, scopes: %{school_id: 7, teacher_id: 12}),
   %{school_id: 7, teacher_id: 12}},
  {Hawk.Authority.new(:teacher, 12, scopes: %{school_id: 7}), :none}
])
```

## Reader

```elixir
defmodule MyApp.Courses.Reader do
  use Hawk.Reader.Resource,
    repo: MyApp.Repo,
    schema: MyApp.Course,
    default_page_size: 100,
    max_page_size: 100

  filter(:id)
  filter(:school_id)
  filter(:teacher_id)

  sort(:id)
  sort(:title)

  preload(:teacher)
  preload(:grades)
end
```

Readers can extract cohesive search capabilities into resource-specific filter
sets. A filter set owns its filters, attach rules, constants, and private helpers;
the Reader continues to own policy, sorting, pagination, preloads, and its
resource-wide scope:

```elixir
defmodule MyApp.Courses.StudentFilters do
  use Hawk.Reader.FilterSet, schema: MyApp.Course

  attach :student, when_filter: [:student_name], preserves_roots: true do
    join(query, :left, [root: course], student in assoc(course, :students), as: :student)
  end

  filter :student_name do
    fn {:eq, name} -> dynamic([student: student], student.name == ^name) end
  end
end

defmodule MyApp.Courses.Reader do
  use Hawk.Reader.Resource,
    repo: MyApp.Repo,
    schema: MyApp.Course

  filter(:id)
  import_filters(MyApp.Courses.StudentFilters)
  sort(:id)
end
```

Imported sets contribute to the Reader's normal `filter_keys/0`,
`filter_handlers/0`, `coordinate_filters/0`, and `join_plan/0` metadata, so
JSON:API parsing, OpenAPI, policies, and cross-set boolean filter expressions use
the composed contract. Duplicate filter keys and join aliases are rejected
rather than silently overwritten, and a set can only be imported by a Reader for
the same schema. Imported attach rules run in filter-set import order before
resource-local attach rules. As with local Reader attaches, every rule triggered
by the active filter keys is applied before the boolean filter AST is compiled.

Attachments default to `preserves_roots: false`. Hawk rejects a filter when a
non-preserving attachment is active but some satisfiable `OR` path does not
require it, because applying that transformation first could silently remove a
valid result. Mark an attachment `preserves_roots: true` only when it keeps every
root row available to the query, such as a normal left join with no root-narrowing
predicate:

```elixir
attach :student, when_filter: [:student_name], preserves_roots: true do
  join(query, :left, [root: course], student in assoc(course, :students), as: :student)
end
```

Root preservation concerns inclusion, not uniqueness: a to-many left join may
still duplicate roots. Declare that fact with `multiplies_roots: true`; Hawk
always counts distinct root identities and exposes the metadata for pagination
diagnostics. A key declared in `when_filter` must semantically require
its attachment whenever that filter can match; custom handlers must not return
`:all` for such a value. If every satisfiable path requires the same attachment,
including through an enclosing policy or forced `AND` filter, a non-preserving
attachment remains valid. Sort-triggered attachments are Reader-owned, but
sorting does not make an otherwise unsafe filter attachment safe: the same
transformation still runs before the `OR` predicate and may remove roots. See
[Understanding `preserves_roots`](preserves-roots.md) for a
beginner-oriented explanation, SQL examples, edge cases, and a testing
checklist.

When Hawk combines policy, forced, and caller filters, overlapping root-field
keys are preserved as boolean `AND` predicates unless the values are identical.
For example, a policy filter `%{country: {:in, ["DK", "NO"]}}` combined with a
caller filter `%{country: "DK"}` compiles as both predicates on the `:root`
binding instead of collapsing to `:none`. This matters for policy narrowing and
for joined filters: preserving the boolean shape keeps `Filter.keys/1` visible to
join planning while still letting the final compiler apply every predicate after
attachments have been selected.

Filter sets are composed dynamically from one metadata snapshot per set. In a
Phoenix development server, changing only a filter-set module is therefore
visible to the next Reader call without caching stale declarations in the
Reader. The generated handlers use external module captures so helpers remain
local to the set and normal code reloading can replace their implementation.

For focused tests, apply a set to an existing root query:

```elixir
query =
  MyApp.Course
  |> from(as: :root)
  |> MyApp.Courses.StudentFilters.apply_to(%{student_name: "Ada"})

assert [%MyApp.Course{}] = MyApp.Repo.all(query)
```

`apply_to/2` validates against only that set and applies its attach rules and
filter compiler. It deliberately does not apply Reader policy, pagination,
preloads, default sorting, or resource scope; those remain Reader and transport
integration-test responsibilities. Readers still compose the complete filter
AST before compilation, preserving `AND`/`OR` expressions across sets.

Nested includes such as `include=grades.student` are turned into nested Ecto
preloads where every layer uses that resource's own reader and policy. Include
paths use external JSON:API relationship names; `source:` aliases are translated
to internal preload keys at every path segment, matching the generated OpenAPI
values. Opening `courses` does not accidentally open `grades` or `students`.
Compound documents
de-duplicate included resources and omit any resource already present in primary
`data`, including when an include path cycles back to the root.

Every reader `preload/1` must be a relationship exposed by the resource's
JSON:API adapter — `mix hawk.validate` rejects a preload with no matching
relationship. A reader cannot preload an association it does not expose, so the
reader and the external surface stay a single set of relationships. Sparse
fieldsets are propagated into included-resource preload projections. Direct
`has_many` relationships can also opt into a per-parent bound:

```elixir
preload(:images, limit: 50)
```

The bound uses a partitioned window query, so it applies to every parent rather
than to the preload batch as a whole. It is intentionally limited to direct
`has_many` associations; many-to-many and through associations must use a
purpose-built relationship endpoint.

Readers apply `default_page_size` when the caller does not request a page size
and reject requests above `max_page_size`. Both default to `100` and can be
overridden per resource. Collection JSON:API responses include `meta.page` with
`size`, `number`, returned `count`, and `has_more`. Hawk fetches one internal
look-ahead row, trims it from the response, and emits `next_cursor` when another
page exists. Cursors are enabled and signed when
`config :hawk, :cursor_secret, ...` is set; use a stable application secret in
every environment. Without it, `has_more` still works and no cursor is emitted,
which keeps existing applications compatible. `page[after]` consumes that
opaque forward cursor and cannot be
combined with `page[number]`; page-number and shorthand `page_size` /
`page_number` parameters remain supported. For Hawk Reader-backed resources,
the internal look-ahead row changes only the SQL limit; numbered-page offsets
continue to use the requested page size. All sorts gain the resource identity
as a deterministic tie-breaker. Reader cursors support nullable sort values and
the explicit `asc_nulls_first`, `asc_nulls_last`, `desc_nulls_first`, and
`desc_nulls_last` sort directions available to server callers. Direct
`has_many` related-resource and relationship-linkage endpoints use the related
reader's pagination settings too, so `GET /courses/:id/grades` and
`GET /courses/:id/relationships/grades` do not preload an unbounded child
collection. Relationship endpoints support numbered pagination only; they
return `400` for `page[after]`. Use `page[number]` and `page[size]` to advance
through a relationship collection.

When a client passes `page[total]=true`, Hawk Reader pages calculate
the authorized, unpaginated distinct-root total with a window count in the same
SQL query and include `meta.page.total_count`. An empty non-first page has no row
to carry the window result and falls back to the separate count query.
Hand-written readers that only implement `all/1` and `count/1` retain the same
fallback.

## Writer

### Authorizing writer relationships

Use `authorize_relationships/1` in a writer's `create` or `update` block to
check referenced records through their Hawk readers instead of duplicating
ownership queries in the write policy:

```elixir
create do
  cast([:student_group_id, :course_id])
  validate_required([:student_group_id, :course_id])
  authorize_relationships([:student_group, :course])
  constraint(:foreign_key, :student_group_id)
  constraint(:foreign_key, :course_id)
end
```

Hawk resolves readers from the model's association metadata. All non-nil
references share **one authorization SQL query**, including declarations
split across multiple steps. Each reader applies its own read policy,
soft-delete filter, and resource scope. The write policy runs first; denied
writes and invalid input perform no relationship authorization query.

Both checks run before your own `validate/1` and `validate_changeset/1` steps, so
a caller who may not make the write learns nothing from a validator that queries
private data. If a validator changes values, they run again. Declare `cast/1` and
`validate_required/1` before your validators, so that a missing field is reported
as missing instead of being refused.

Updates check the effective foreign keys, including unchanged references.
Optional nil references are skipped; required ones need `validate_required`.
Missing, inaccessible, and soft-deleted records produce the same authorization
denial, with a base error on form changesets. Even system authorities retain
the reader's lifecycle filters. Malformed identifiers produce validation errors.

For deletion, declare the references whose visibility grants permission to
remove the model:

```elixir
delete do
  authorize_relationships([:student_group])
end
```

A delete block enables hard deletion and accepts only relationship authorization
steps. Multiple declarations share one authorization query, after the delete
policy passes. Only declared relationships are checked; this lets an application
remove an assignment to archived content while requiring access to its group.

Combine the block with `soft_delete(:deleted_at)` in either declaration order to
check relationships for both reversible `delete/2` and explicit `hard_delete/2`.
Each operation retains its own write policy. `restore/2` uses its separate policy
and does not run the delete block. Existing `delete(:default)` and
`soft_delete/1` declarations keep their behavior when no block is provided.

When reference eligibility differs from ordinary visibility, declare a
purpose-built reader and pass it explicitly:

```elixir
authorize_relationships([:student_group, student: MyApp.EnrollableStudents.Reader])
```

The override must use the writer's repo. This also supports plain Ecto schemas
without Hawk association metadata. Authorization checks visibility; it does
not grant permission to modify the related record or replace the write policy's
role/readonly checks. Conditions relating two records (for example, requiring
their organizations to match) still need an application policy or constraint.
Keep database foreign-key constraints: the authorization query does not lock
related records or replace transactional/concurrency guarantees.

### Writer example

```elixir
defmodule MyApp.Courses.Writer do
  use Hawk.Writer.Resource,
    model: MyApp.Course,
    repo: MyApp.Repo,
    policy: MyApp.Courses.Policy

  create do
    defaults(registration_state: "draft")
    cast([:title, :teacher_id, :registration_state])
    validate_required([:title, :teacher_id])
    validate(&reject_reserved_title/1)
  end

  update do
    cast([:title, :teacher_id])
    validate(&reject_reserved_title/1)
  end

  delete(:default)

  defp reject_reserved_title(context) do
    case Ecto.Changeset.get_change(context.changeset, :title) do
      "Forbidden" -> {:error, :title, "is reserved"}
      _title -> :ok
    end
  end
end
```

`Hawk.Writer.Resource` generates `change_create/2` / `create/2` and
`change_update/3` / `update/3` from the same pipelines. `change_*` functions
return non-persisting changesets with `action: :validate`, which is the boundary
LiveView form helpers use for live validation errors. `create/2` and `update/3`
keep owning persistence through the repository boundary. `delete(:default)`
generates a policy-checked `delete/2` that crosses the same repository boundary.

For resources with reversible deletion, declare the lifecycle field on both
the reader and writer:

```elixir
# Reader
soft_delete(:deleted_at, expose: [:include, :only])

# Writer
soft_delete(:deleted_at)
```

The reader adds `deleted_at IS NULL` independently of authorization and caller
filters. Application code can select `deleted: :include` or `deleted: :only`;
the `:expose` list makes those modes available to JSON:API clients as
`filter[deleted]=include` and `filter[deleted]=only`. Authorization filters are
always retained. The writer makes `delete/2` set the timestamp and generates
explicit `restore/2` and `hard_delete/2` functions. Policies can narrow the
latter operations with `restore_roles:` and `hard_delete_roles:` on `write/1`.

A read-only resource still keeps a writer sibling and declares `write(:never)`
in its policy — writes are gated by the policy, not by omitting the writer, so a
mutation attempt returns `403` instead of a `404`/`500` from a missing delegate.
The `create`/`update`/`delete` blocks are required for that `403` path; the `cast`
field lists keep the writer ready if the policy is later relaxed. Run
`mix hawk.gen.resource MyApp.Things MyApp.Thing --read-only` to scaffold the
whole set.

Supported create/update DSL steps are `defaults/1`, `cast/1`, `validate_required/1,2`,
`validate/1`, `validate_changeset/1`, and `constraint/2`. Custom `validate/1` functions
can be reused in create and update pipelines when domain validation is not just
standard Ecto changeset validation. Hand-written writers can expose the same form
boundary with `change_create/2` and `change_update/3` when they need custom
pipelines.

`constraint/2` is the one-step way to declare the most common database constraints
without the `validate_changeset(fn cs -> ... end)` indirection. It desugars to the
matching `Ecto.Changeset` constraint validator and renders through the error
pipeline at the external JSON:API pointer:

```elixir
create do
  cast([:email, :user_id])
  validate_required([:email])
  constraint(:unique, :email, name: :email_user_id_unique)
  constraint(:foreign_key, :user_id, name: :enrollments_user_id_fkey)
end
```

`kind` is one of `:unique`, `:foreign_key`, `:assoc`, `:check`, or `:exclusion`;
`opts` are passed straight through to the Ecto constraint function.
