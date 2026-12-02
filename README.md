<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/Raphexion/hawk/main/assets/hawk-light.png">
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/Raphexion/hawk/main/assets/hawk-dark.png">
    <img alt="hawk logo" src="https://raw.githubusercontent.com/Raphexion/hawk/main/assets/hawk-light.png" width="320">
  </picture>
</p>

<p align="center">
Hawk is an independent project developed on my own time, with support from
<a href="https://github.com/landfolk">Landfolk</a>. Landfolk provided encouragement,
a strong engineering environment, and AI tooling that helped make this work possible.
The project direction, implementation choices, and any remaining rough edges are my own.
</p>

<p align="center">
If you are interested in AI-assisted software development and thoughtful product engineering,
see <a href="https://github.com/landfolk/jobs">Landfolk Jobs</a>.
</p>

# Hawk

Policy-safe Ecto resources shared by JSON:API and Phoenix LiveView.

Hawk connects models, policies, readers, writers, and adapters through one resource
contract. Declare access rules once; use the same resource from controllers,
LiveViews, and background jobs. OpenAPI descriptions and contract tests build on
those declarations.

Your application owns its Repo, migrations, authentication, supervision tree, and
UI. Hawk owns the reusable resource boundary, not the application around it.

> [!WARNING]
> Hawk is under heavy development. Until a stable release, expect breaking
> changes to APIs, generated code, conventions, and recommended patterns.

## Installation

Hawk is not published on Hex yet. Add it to an existing Phoenix application:

```elixir
def deps do
  [
    {:hawk, github: "Raphexion/hawk", tag: "v0.13.2"}
  ]
end
```

```sh
mix deps.get
```

Hawk requires Elixir 1.19 or later and depends on Ecto, Postgrex, Phoenix, and
Phoenix LiveView. Your application must configure and supervise its own Repo.

## One complete resource

This example exposes a course catalog with public reads and admin-only writes.
It assumes an existing Phoenix application with `MyApp.Repo`. Start with a
migration for a UUID-keyed table:

```elixir
defmodule MyApp.Repo.Migrations.CreateCourses do
  use Ecto.Migration

  def change do
    create table(:courses, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :title, :string, null: false
    end
  end
end
```

Place each module below in its own file under `lib/my_app/`. The sibling names
are the convention that connects the resource parts.

### Model and policy

```elixir
defmodule MyApp.Course do
  use Hawk.Model

  model "courses" do
    field(:title, :string)
  end
end

defmodule MyApp.Courses.Policy do
  use Hawk.Policy

  read do
    role(:public, :all)
    role(:admin, :all)
  end

  write(roles: [:admin])
end
```

Public access is readonly and still goes through the policy. For tenant or
ownership boundaries, use [scoped policies](guides/resources.md#policy).

### Reader and writer

```elixir
defmodule MyApp.Courses.Reader do
  use Hawk.Reader.Resource,
    repo: MyApp.Repo,
    schema: MyApp.Course

  filter(:id)
  sort(:id)
  sort(:title)
end

defmodule MyApp.Courses.Writer do
  use Hawk.Writer.Resource,
    model: MyApp.Course,
    repo: MyApp.Repo,
    policy: MyApp.Courses.Policy

  create do
    cast([:title])
    validate_required([:title])
  end

  update do
    cast([:title])
    validate_required([:title])
  end

  delete(:default)
end
```

Readers enforce policy filters and bounded pagination. Writers authorize,
validate, and persist changes. Callers must pass a server-resolved authority;
never accept a role or authority from request parameters.

### Adapter and facade

```elixir
defmodule MyApp.Courses.JsonApi do
  use Hawk.JsonApi.Resource

  type("courses")
  attribute(:title, writable: true)
end

defmodule MyApp.Courses do
  use Hawk.Resource,
    model: MyApp.Course,
    live_view: false
end
```

This example opts out of LiveView. To add it, declare a sibling
`MyApp.Courses.LiveView` adapter and remove `live_view: false`; see the
[LiveView guide](guides/live-view.md).

### Expose and use it

```elixir
defmodule MyAppWeb.CourseController do
  use Hawk.JsonApi.Controller,
    resource: MyApp.Courses,
    public: true
end
```

Inside your Phoenix router, outside any scope that adds a module alias:

```elixir
import Hawk.JsonApi.Router

hawk_json_api MyApp.Courses, MyAppWeb.CourseController,
  path_prefix: "/api/v1"
```

Public callers can read `/api/v1/courses`; writes are denied by the policy.
For authenticated writes, your request pipeline must assign a verified
`Hawk.Authority` as `conn.assigns.hawk_authority` before the controller runs.
See [authentication and authority](guides/authentication.md).

The same facade works without HTTP:

```elixir
MyApp.Courses.all(authority: Hawk.Authority.public())

# In trusted server code, after authenticating the user and resolving their role:
authority = Hawk.Authority.new(:admin, authenticated_user.id)
MyApp.Courses.create(%{title: "Introduction to Elixir"}, authority)
```

Run the migration and validate the resource contract:

```sh
mix ecto.migrate
mix compile --warnings-as-errors
mix hawk.validate
```

`mix hawk.validate` catches missing siblings and mismatches between the model,
policy, reader, writer, and adapters. Run it in your application's CI too.
For scaffolding an existing schema, use
[`mix hawk.gen.resource`](guides/development.md#resource-generator).

## Guides

| Guide | Topics |
| --- | --- |
| [Resources](guides/resources.md) | Conventions, identity, policies, readers, pagination, writers, relationship authorization |
| [JSON:API](guides/json-api.md) | Attributes, relationships, controllers, routes, errors, filters, includes |
| [LiveView](guides/live-view.md) | Adapters, forms, source paths, single-resource and composed pages |
| [Authentication and authority](guides/authentication.md) | Verified JWTs, sessions, Plug, phx.gen.auth |
| [Real-time updates](guides/real-time.md) | PubSub, refresh, transaction boundaries, tenant isolation |
| [OpenAPI](guides/openapi.md) | Specification generation, supported operations, request/response contracts |
| [Queries and actions](guides/queries-and-actions.md) | Derived collections, custom actions, multi-step mutations, plans |
| [Development and testing](guides/development.md) | Generators, validation, contract tests, telemetry, formatting |
| [Contributing](guides/contributing.md) | Changelog policy, compile-time contracts, runtime metadata lookup |

Further explanations: [understanding `preserves_roots`](guides/preserves-roots.md)
and [the access-token authentication flow](guides/access-token-authentication.md).

See [CHANGELOG.md](CHANGELOG.md) for release history and
[LICENSE](https://github.com/Raphexion/hawk/blob/main/LICENSE) for the MIT license.
