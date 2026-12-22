# JSON:API

[Back to Hawk](../README.md#guides)

## JSON:API adapter

New resources should keep JSON:API exposure in a sibling adapter module:

```elixir
defmodule MyApp.Courses.JsonApi do
  use Hawk.JsonApi.Resource

  type("courses")
  doc("A course taught by a teacher.")

  attribute(:title,
    writable: true,
    doc: "Human-readable course title.",
    example: "Math"
  )

  attribute(:slug,
    source: :public_slug,
    creatable: true,
    updatable: false
  )

  relationship(:teacher,
    writable: true,
    doc: "The teacher responsible for the course.",
    example: %{type: "teachers", id: "..."}
  )

  visibility do
    role(:public, hide: [:slug])
  end
end
```

Field visibility rules are subtractive: the adapter declares the full resource
shape once, and each role may only remove declared attributes or relationships
with `hide:`. Hawk applies the same visibility rules when parsing sparse
fieldsets/includes, rendering JSON:API documents, and selecting root query
columns, so hidden schema fields are not read just to be discarded later. Visible
computed attributes should declare their `source:` when they depend on a backing
schema field.

`writable: true` means both creatable and updatable. Use `creatable:` and
`updatable:` when create/update capabilities differ. `source:` maps the external
JSON:API name to the internal model/writer attr for both rendering and request
payloads. Read-only relationships can expose normal Ecto associations, including
`many_to_many` projections over internal join schemas. Writable relationships
must be `belongs_to` associations because Hawk maps them to the owning foreign
key passed into the writer. Mutating `has_many`, `has_one`, or `many_to_many`
relationships should be modeled as explicit writer/action workflows.

## JSON:API controller

When the controller points at a `Hawk.Resource` facade, Hawk infers the model from the resource:

```elixir
defmodule MyAppWeb.CourseController do
  use Hawk.JsonApi.Controller,
    resource: MyApp.Courses,
    public: true
end
```

The backing model is resolved from the facade; the controller does not accept
a `:model` opt.

Responses use the exact JSON:API media type `application/vnd.api+json` without a
`charset` parameter. When a request sends `Content-Type`, it must use that media
type with only the JSON:API `ext`/`profile` parameters; Hawk returns `415` for an
unsupported media type or parameter. When a request sends `Accept`, it must allow
JSON:API directly or through a wildcard; Hawk returns `406` when no acceptable
media range remains.

Generated controller modules implement the Phoenix controller/Plug contract, so
they can be targeted directly by Phoenix routes without a host-application
adapter.

Generated actions follow resource capabilities:

- `index/2`
- `show/2`
- `create/2` (the writer is a required sibling; writes are gated by the policy)
- `update/2` (the writer is a required sibling; writes are gated by the policy)
- `delete/2` (the writer is a required sibling; writes are gated by the policy)
- `relationship/2` for `GET .../:id/relationships/:relationship`
- `related/2` for `GET .../:id/:relationship`
- `hawk_action/2` for `POST .../:id/-actions/:action`

JSON:API update documents must include both `data.type` and `data.id`; the body
ID must match the full UUID in the request path. Hawk rejects missing or
conflicting update identity with `400` rather than silently ignoring it.

`Hawk.JsonApi.Routes.routes/2` returns the same capability-aware route specs for
framework/router integration:

```elixir
Hawk.JsonApi.Routes.routes(MyApp.Courses, path_prefix: "/api/v1")
```

Routers can use the macro adapter to emit ordinary `get/3`, `post/3`, `patch/3`,
and `delete/3` calls from those specs:

```elixir
import Hawk.JsonApi.Router

hawk_json_api MyApp.Courses, MyAppWeb.CourseController,
  path_prefix: "/api/v1"
```

The macro validates that every emitted route points at an exported controller
action, so capability drift fails while the router compiles.

### Errors

Controller errors use canonical `%Hawk.Error{}` structs internally and render
JSON:API documents at the adapter boundary:

- invalid include/filter/sort/page: `400`
- invalid request document shape, resource type, attributes, or relationships: `400`
- authorization failure: `403`
- missing record, custom action, or relationship endpoint: `404`
- validation failure: `422`
- successful deletion: `204 No Content` with an empty body

Validation error `source.pointer` values map back to the external JSON:API name
a client sent. An attribute declared with `source:` (e.g. `attribute(:name,
source: :title)`) renders a validation error at `/data/attributes/name`, not the
internal `/data/attributes/title`; a `belongs_to` foreign key renders at
`/data/relationships/{external}`. `Hawk.JsonApi.Schema.external_pointer/2` owns
that reverse mapping.

### Short IDs

`show/2` accepts either a full UUID or a short ID, defined as the first
8 hexadecimal characters of a UUID. Short IDs are a human convenience for simple
read-only member lookups only:

- `GET /courses/:id` accepts full UUIDs and short IDs.
- mutations (`PATCH`, `DELETE`), custom actions, relationship endpoints, and
  request body relationship identifiers require full UUIDs.

Hawk keeps this deliberately prudent because short IDs are prefixes, not stable
identifiers. A short ID lookup resolves through an indexed UUID range, bounded to
2 rows: no match returns `404`, exactly one match returns that resource, and
multiple matches return `400` with an ambiguous-prefix error. Mutating through a
prefix would make ambiguity dangerous, so write paths require full UUIDs.

The OpenAPI contract reflects this split: the `show` `id` parameter documents
that it accepts short IDs, while `PATCH`/`DELETE`/`-actions`/relationship/
related operations declare `id` with `format: "uuid"`, so clients know which
lookups are lenient and which are strict.

The range lookup is designed for PostgreSQL UUID primary keys: Hawk turns the
8-character prefix into a lower/upper UUID bound and queries the `id` field with
`>=` / `<=`, so the normal btree UUID index can be used. Hawk intentionally avoids
`id::text LIKE 'prefix%'`, which is easier to write but can force scans or require
a separate functional index.

### Query parameters

Hawk rejects unknown query parameter names made only from lowercase ASCII letters
with `400`; JSON:API reserves that namespace for specification parameters. Host
applications can use implementation-specific parameter names containing a
non-letter separator (for example `analytics_mode`) and process them before Hawk;
Hawk ignores those custom parameters.

Collection requests accept JSON:API's ordered, comma-separated sort syntax.
Every field must be declared by the Reader; prefix a field with `-` for descending
order:

```text
/api/v1/courses?sort=title,-id
```

Collection requests support filters explicitly declared by the Reader. Declaring
an integer schema field once keeps the query surface deliberate while enabling
exact and range filtering automatically:

```elixir
defmodule MyApp.Courses.Reader do
  use Hawk.Reader.Resource,
    repo: MyApp.Repo,
    schema: MyApp.Course

  filter(:credit_count)
end
```

Resource callers use bare values for equality and operator tuples for comparisons:

```elixir
MyApp.Courses.all(authority: authority, filter: %{credit_count: 2})
MyApp.Courses.all(authority: authority, filter: %{credit_count: {:gt, 5}})
MyApp.Courses.all(authority: authority, filter: %{credit_count: {:lt, 3}})
```

The equivalent JSON:API query parameters are:

```text
/api/v1/courses?filter[credit_count]=2
/api/v1/courses?filter[credit_count][gt]=5
/api/v1/courses?filter[credit_count][lt]=3
```

`gt`/`lt` are strict comparisons; `gte`/`lte` are inclusive. Integer filters
also support `eq`, `neq`, `in`, and `not_in`. Hawk casts query-string operands
to integers before building the Ecto query, returns `400` for invalid integer
values, and rejects text-only operators such as `like`/`ilike` on integer fields.
Filter names are Reader keys; JSON:API attribute `source:` aliases do not rename
the filter contract. Custom `filter/2` handlers continue to own their operand
semantics. The same nested query shape applies to other declared filters:

```text
/api/v1/courses?filter[school_id]=school-1&filter[active][eq]=true&filter[name][ilike]=%25math%25
```

### Custom handlers and operators

A custom handler receives the normalized `{operator, value}` tuple and decides
which operators it supports by the clauses it declares. When no clause matches,
Hawk answers `400` with a detail naming the filter and operator (for example
`filter "kind" does not support operator :neq with the given value`) instead of
a `500`. This works for anonymous functions and local or remote function
captures. Only unmatched clauses of the function returned by the filter block
are translated; a `FunctionClauseError` raised by a helper or nested callback
the handler calls still propagates, so real bugs are not hidden.

To reject a value yourself, raise `Hawk.InputError` with a message that is safe to
show to the client:

```elixir
filter :term do
  fn {:eq, term} ->
    unless term in ["spring", "autumn"], do: raise(Hawk.InputError, "term must be spring or autumn")
    dynamic([root: course], course.term == ^term)
  end
end
```

An `ArgumentError` raised in a filter handler, for example by
`String.to_integer/1`, also answers `400`. Everywhere else in your code it is a
bug: Hawk lets it through as a server error and does not show its message.

### Internal filters

Some Reader filters exist only for policy scopes, queries, or server code, such
as a `visible_to` scope or a column a LiveView narrows by. Declare them with
`internal: true` to keep them out of the public contract:

```elixir
filter(:kind, internal: true)

filter :visible_to, internal: true do
  fn {:eq, user_id} -> dynamic([root: row], row.owner_id == ^user_id) end
end
```

Server code and policy read filters use them as before. JSON:API requests that
send them get `400 unknown filter key`, and OpenAPI and the plans spec do not
list them. Readers expose `filter_keys/0` (every key), `public_filter_keys/0`,
and `internal_filter_keys/0`. `Hawk.Reader.FilterSet` filters accept the same
option. A `Hawk.Query` may map a public query filter onto an internal source
filter: the query declares its own public contract.

### Structured custom filter values

Custom Reader filters can explicitly opt into structured JSON:API objects:

```elixir
filter :score_range, value: :object do
  fn {:eq, %{"minimum" => minimum, "maximum" => maximum}} ->
    minimum = String.to_integer(minimum)
    maximum = String.to_integer(maximum)

    dynamic(
      [root: grade],
      grade.score >= ^minimum and grade.score <= ^maximum
    )
  end
end
```

```text
/grades?filter[score_range][minimum]=7&filter[score_range][maximum]=12
```

The opt-in is available only to custom filters with a handler block. Hawk
requires the outer value to be an object, recursively preserves nested maps,
lists, and scalar leaves, and keeps caller-controlled nested keys as strings.
After normal filter normalization, the handler receives `{:eq, object}` exactly
as shown above. The application remains responsible for required members, member
value types, and domain semantics. Filters without `value: :object` retain the
strict scalar-or-single-operator contract.

### Coordinate near filters

Coordinate filtering is an opt-in read capability over an indexed PostGIS
`geography(Point, 4326)` column. Hawk does not make PostGIS mandatory for
resources that do not declare coordinate filters. Applications using the
capability add Hawk's optional GeoPostGIS dependency directly:

```elixir
{:geo_postgis, "~> 3.7"}
```

Configure the Postgrex extension as described by
[GeoPostGIS](https://geo-postgis.hexdocs.pm/readme.html):

```elixir
Postgrex.Types.define(
  MyApp.PostgresTypes,
  [Geo.PostGIS.Extension] ++ Ecto.Adapters.Postgres.extensions(),
  json: Jason
)

config :my_app, MyApp.Repo, types: MyApp.PostgresTypes
```

The host application owns the PostGIS extension, geography column, and GiST
index. Keep the column itself as geography — Hawk deliberately does not cast the
indexed column inside the query:

```elixir
execute "CREATE EXTENSION IF NOT EXISTS postgis"
execute "ALTER TABLE campuses ADD COLUMN location geography(Point, 4326)"
execute "CREATE INDEX campuses_location_gist_index ON campuses USING GIST (location)"
```

Declare the Ecto field and an explicit Reader maximum:

```elixir
# Model. Geo.Point coordinates use {longitude, latitude} order.
field(:location, Geo.PostGIS.Geometry)

# Reader
filter(:location, type: :coordinates, max_radius_meters: 100_000)
```

Resource callers use the `near` operator:

```elixir
MyApp.Campuses.all(
  authority: authority,
  filter: %{
    location:
      {:near, %{lat: 55.6761, lng: 12.5683, radius_meters: 10_000}}
  }
)
```

The equivalent JSON:API request is:

```text
/campuses?filter[location][near][lat]=55.6761&filter[location][near][lng]=12.5683&filter[location][near][radius_meters]=10000
```

Hawk validates latitude (`-90..90`), longitude (`-180..180`), a positive radius,
the declared maximum, required keys, and unknown keys before querying. Invalid
JSON:API input returns `400`; rows with `null` locations do not match. `near`
filters with PostGIS
[`ST_DWithin`](https://postgis.net/docs/en/ST_DWithin.html), whose geography
radius is measured in meters and whose bounding-box check can use the GiST index.
It filters only — it does not implicitly sort by distance or expose distance in
the response.

This slice is intentionally read-only. The host application owns coordinate
writes and JSON:API attribute serialization, including construction of
`%Geo.Point{coordinates: {lng, lat}, srid: 4326}` values.

Sparse fieldsets use standard JSON:API `fields[type]` params on collection,
member, and related-resource responses. Fieldsets apply independently per
resource type, including included resources:

```text
/api/v1/courses?include=teacher&fields[courses]=title,teacher&fields[teachers]=name
```

Member GETs also accept `include`, with either a full UUID or a short ID:

```text
/api/v1/courses/1234abcd?include=teacher,grades.student
```

Each included relationship is loaded through its own reader and policy.
Unknown or role-hidden include paths return `400`. On both collection and
member GETs, a sparse fieldset can omit a relationship while that
relationship's resource is still requested through `include`; the response
keeps the fieldset and renders the accessible related resource in `included`.
