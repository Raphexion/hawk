# OpenAPI

[Back to Hawk](../README.md#guides)

```elixir
defmodule MyAppWeb.OpenApiController do
  use Hawk.OpenApi.Controller,
    title: "My API",
    version: "1.0.0",
    path_prefix: "/api/v1",
    resources: [MyApp.Courses, MyApp.Grades],
    servers: [%{url: "https://api.example.com"}],
    security: [%{"bearerAuth" => []}],
    security_schemes: %{
      bearerAuth: %{type: "http", scheme: "bearer", bearerFormat: "JWT"}
    }
end
```

The controller serves the spec as `application/json` (an OpenAPI document is
JSON, not a JSON:API resource). It passes `:title`, `:version`, `:description`,
`:contact`, `:path_prefix`, `:license`, `:servers`, `:security`,
`:security_schemes`, and `:extra_paths` straight through to
`Hawk.OpenApi.spec/2`.
`Hawk.OpenApi.spec/2` takes `Hawk.Resource` facades. Facades with `json_api: false`
are omitted because this OpenAPI generator documents the JSON:API surface only.
The controller exposes `spec/0` and `show/2`. The specification is composed from
Hawk resource declarations and the same `Hawk.JsonApi.Routes` route specs used for
capability-aware routing. Response schemas require the JSON:API members Hawk
always emits (`data`, resource `type`/`id`, and error-document `errors`) so
generated clients do not type them as optional. Success documents also describe
optional top-level `links`, compound-document `included`, pagination `meta.page`,
resource links, and relationship links using reusable component schemas. The
spec also includes JSON:API adapter schemas, request bodies, error documents,
`406`/`415` media-type negotiation responses, sort parameters, pagination
parameters, valid include paths, declared
`/-actions/` operations, relationship routes, the optional `path_prefix`, and
optional resource organization metadata.

## Declaring supported operations

Supported operations are API capabilities, not authorization decisions. Declare
an allowlist in the JSON:API adapter when a resource supports only some actions:

```elixir
use Hawk.JsonApi.Resource

type("course-entries")
name("course entry")
operations([:index, :show, :create, :delete, :action])
```

Both generated routes and OpenAPI use this declaration: this example has no
PATCH route. Supported names are `:index`, `:show`, `:create`, `:update`,
`:delete`, `:action`, `:relationship`, and `:related`. Omit `operations/1` for
all available operations, or pass `[]` for no routes. Policies still authorize
each request; an allowlist cannot enable mutations under `write(:never)` or
invent undeclared custom/lifecycle actions. Empty writable field lists do not
implicitly remove operations: actions may intentionally require no input.
Manually mounted controller actions are the host's responsibility; the allowlist
controls Hawk-generated routes, not the exported controller functions.

`name/1` is a singular external label for operation summaries, avoiding English
pluralization guesses. Without it Hawk uses the singular model module name.
Resource `doc/1` describes both the resource schema and standard operations;
custom actions retain their own documentation.

## Contract structure

OpenAPI 3.1 output uses JSON Schema `examples` arrays (the adapter's `example:`
DSL remains a single example). Common errors are references to
`components.responses`; read IDs, UUID-only IDs and includes use
`components.parameters`. Consumers inspecting the spec map must resolve those
references rather than assume inline objects. Resource-dependent query parameters
and successful responses remain inline. Application-owned `extra_paths` are
merged unchanged; Hawk does not rewrite their media types or error contracts.

Collection `page[size]` parameters expose the reader's `default_page_size/0`
and `max_page_size/0` as schema `default` and `maximum`, rather than inventing
API-wide limits. Explicitly unconfigured (`nil`) values are omitted. Readers
without those callbacks use the controller's fallback of 100.

Member GET IDs have a pattern accepting a full UUID or exactly eight hex
characters. Mutations, actions and relationship endpoints require full UUIDs.
JSON:API content negotiation can return 406 for Accept and 415 for a supplied
unsupported Content-Type, including on bodyless requests. Security declarations
and authentication enforcement remain host-owned; declaring global security
also documents 401 on generated operations. No concurrency policy is inferred:
hosts must document and enforce any version headers or compare-and-swap fields.

Custom actions automatically appear in the OpenAPI/Swagger spec as `POST`
operations under paths such as `/api/v1/courses/{id}/-actions/open-registration`.
Their request bodies are documented as JSON:API documents with a `meta` object,
and successful responses use the normal resource schema.

Add `tag/1` and `group/1` inside the JSON:API adapter to make Swagger UI
 easier to navigate:

```elixir
defmodule MyApp.Courses.JsonApi do
  use Hawk.JsonApi.Resource

  type("courses")
  tag("Academics")
  group("Courses")
  doc("A course taught by a teacher at a school.")
end
```

`tag/1` becomes the OpenAPI operation tag and top-level tag entry. `group/1` is
emitted as `x-resource-group`; Hawk also emits `x-resource-type` so downstream
clients and docs can keep related JSON:API resources together without guessing
from path names. Pass `tag/2` with a `:description` to populate the top-level
tag's description (Swagger UI shows it next to the group), which keeps the spec
free of `tag-description` warnings:

```elixir
tag("Academics", description: "Academic resources: courses, grades, and enrollments.")
```

Every resource has an operation tag, defaulting to its external type when no
`tag/1` is declared. Multiple resources sharing a tag name collapse to one
top-level tag entry; when any declares a description, that description wins.
Otherwise Hawk supplies a neutral description.

Relationship schemas are typed from the model association: a `belongs_to`/
`has_one` relationship renders as a to-one `data` identifier or `null`, and a
`has_many`/`many_to_many` relationship renders as a `data` array of identifiers.
Request relationship objects require `data`, and each non-null identifier
requires the related JSON:API `type` and an `id`, matching request validation.
The target type is resolved from the association (or the related model's adapter
by convention), so no per-relationship `:resource` opt is needed.

For a non-null parent on writes, declare the constraint explicitly:

```elixir
relationship(:school, writable: true, required: :create, nullable: false)
```

`required: :create` documents that the key must be present on creation;
`nullable: false` rejects an explicitly submitted `data: null` and removes null
from that write schema, including PATCH. Omitted PATCH relationships remain
unchanged. Existing to-one relationships permit null unless explicitly
constrained. Writers still enforce requiredness and domain validation. Read
linkage remains nullable because the related resource may be hidden by policy.
To-many linkage is always an array, including when empty.

`JsonApiIncludedResource` uses typed alternatives for resources supplied to the
spec, honoring the selected presentation. A generic branch permits **only types
not declared in the spec**, since related resources may be reachable through
includes without being registered as standalone endpoints. Known types cannot
use this fallback to evade their schema. Hawk does not crawl associations or
impose a closed include graph, and optional fields remain optional for sparse
fieldsets and policy projections.

Frontend teams can generate TypeScript from that OpenAPI contract with their
preferred tooling, for example:

```bash
npx openapi-typescript http://localhost:4000/openapi.json -o src/api/types.ts
```

Hawk intentionally stays centered on the backend contract instead of owning a
frontend generator or client runtime.
