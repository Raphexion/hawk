# Development and testing

[Back to Hawk](../README.md#guides)

## Tracing

Hawk traces every JSON:API request, read, write, action and plan, with its duration,
role and result. Production fails in ways nobody predicted, and context that was not
recorded at the time cannot be added afterwards, so this is on from the start.

Each application decides once, in `config/config.exs`. `mix hawk.validate` fails
until it does:

```elixir
config :hawk, :tracing, true
```

To send the spans somewhere, install an SDK and an exporter:

```elixir
# mix.exs, exporter first so that it starts before the SDK
{:opentelemetry_exporter, "~> 1.8"},
{:opentelemetry, "~> 1.5"}
```

```text
hawk.request MyApp.Grade update     role=teacher  status=403  denied_by=policy  ids.id=…
├─ hawk.read MyApp.Grade one        result=ok
└─ hawk.write MyApp.Grade update    result=not_authorized  denied_by=policy
```

An open LiveView makes no web requests, so Hawk also traces opening a page, changing
its address and every event, with the reads and writes each one causes:

```text
hawk.live MyAppWeb.GradeLive save   operation=handle_event  live_action=edit
└─ hawk.write MyApp.Grade update    result=ok
```

These spans carry the names of views, components and events. Keep values out of event
names: write `phx-click="delete" phx-value-id={id}`, not `phx-click={"delete-#{id}"}`.

Phoenix does not announce `handle_info`, `start_async` or `assign_async`, so reads made
there start a trace of their own.

A request span has what you need on its own: who called, which record, the result,
and why it was refused or which fields were invalid.

Traces carry names and record ids, never other values. Hide ids that should not leave
the application on the model they belong to, or by name everywhere:

```elixir
use Hawk.Model, hide_from_traces: [:id]
config :hawk, :tracing, hide: [:identity]
```

`Hawk.Telemetry` lists the events and exactly which ids they carry. Ids still point at
people: limit who can read traces and how long they are kept.

Add the OpenTelemetry instrumentation for your web server and for Ecto to get the
HTTP request above these spans and the SQL queries below them. Where traces are
sent, how many are kept, and for how long is your application's configuration.

Those spans follow their own rules, and they do hold private values. The web server
records the full path, which may contain a login token or an invite, the query string
and the caller's address. Ecto records database error messages, which quote the row.
Clean every span in one place before it is exported, with a span processor that wraps
the SDK's own:

```elixir
# config/config.exs, with the exporter set in config/runtime.exs
config :opentelemetry, processors: [{MyAppWeb.Tracing.Processor, %{exporter: :none}}]

defmodule MyAppWeb.Tracing.Processor do
  @behaviour :otel_span_processor

  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  def start_link(config), do: :otel_batch_processor.start_link(config)
  defdelegate on_start(ctx, span, config), to: :otel_batch_processor
  defdelegate force_flush(config), to: :otel_batch_processor

  def on_end(span, config) do
    span |> clean() |> :otel_batch_processor.on_end(config)
  rescue
    _error -> :dropped
  end

  # clean/1: for spans of kind :server, keep an allow list of attributes and replace
  # the path with its route (Phoenix.Router.route_info/4). For all spans, empty the
  # status message and the events.
end
```

Also set `OpentelemetryBandit.setup(public_endpoint: true)`, so that callers cannot
decide what is traced, and use a sampler that drops health checks, static files and
the paths of web sockets, such as `/live/websocket`. Otherwise they outnumber the real
requests.

Two things to expect:

- The exporter may log `OTLP exporter failed to initialize` once at startup. It tries
  again a few seconds later.
- The batch processor exports in the background and drops spans when it is full. A test
  that reads spans must first send a marker span, again and again until one arrives, or
  it also receives the spans of earlier tests.

Useful questions to start with: which `hawk.model` and `hawk.operation` are slow,
which `hawk.role` gets `not_authorized`, which requests end as `invalid`, and whether
a problem follows one `enduser.id` or `hawk.scopes.school_id`. Under a slow `hawk.live`
or `hawk.request`, look for the same query repeated: a page that loads everything again
after each change, or a handwritten policy that looks up the same parent twice.

Traces can be sampled or lost. They are not an audit log: for a record of who
changed what, use the writer's `:audit` hook, which runs in the write's transaction.

For metrics without OpenTelemetry, attach to the events directly:

```elixir
summary("hawk.request.stop.duration", unit: {:native, :millisecond}, tags: [:model, :operation]),
counter("hawk.write.stop.duration", tags: [:model, :operation, :result])
```

## Generators and validation

## Resource generator

For a quick skeleton around an existing Ecto schema, use:

```bash
mix hawk.gen.resource MyApp.Courses MyApp.Course \
  --repo MyApp.Repo \
  --attributes title,code \
  --relationships school,teacher \
  --filters school_id,teacher_id \
  --preloads school,teacher
```

This creates the facade, policy, reader, JSON:API adapter, LiveView adapter, and
writer skeleton. Pass `--read-only` to gate writes with `write(:never)` in the
policy; the writer skeleton is still emitted, so the routes and handlers exist
and refuse writes. Pass `--web MyAppWeb` to also generate a Phoenix JSON:API controller,
clickable LiveView index/show modules and templates, and a router snippet file
beside the generated web files. The generated LiveViews use
`Hawk.Authority.Session.authority_or_public/1`, so they work for public demos and
can later pick up a session-backed authority. The generator is intentionally
conservative: it gives you the standard Hawk shape, then you tighten policy,
filters, labels, docs, and writer rules by hand.

## Validation gate

`use Hawk.Resource` performs best-effort validation at compile time, but checks
that need a *missing* sibling are silently deferred so a facade can compile
before its siblings during incremental edits, code generation, or parallel
compilation. A *present but malformed* sibling still fails fast — that is real
contract drift, not a write-order artifact. Transitive nested Reader checks are
always deferred because a running development node may still have the previous
Reader BEAM loaded while recompilation is in progress.

`mix hawk.validate` is the authoritative, order-independent gate. It validates
every discovered Hawk resource in strict mode (missing siblings raise) and runs
the full `Hawk.ResourceContract` cross-checks. The `mix test` alias runs it
first, so `mix test` is the complete local gate — contract validation plus the
suite, same path CI takes:

```bash
mix test                          # mix hawk.validate + the test suite
mix hawk.validate                # discover and validate all Hawk resources
mix hawk.validate MyApp.Courses  # validate explicit resource(s)
```

Nested Reader metadata is not copied into the resource facade. LiveView helpers
derive their declared preload paths on each call, and nested preloading asks the
currently loaded Reader modules for their metadata. Phoenix code reloading can
therefore replace a LiveView adapter or Reader without leaving a stale preload
contract in another compiled module; the next request uses the reloaded module.
Run `mix hawk.validate` in CI after `mix compile --warnings-as-errors` to enforce
the complete cross-module contract once compilation has settled.

`mix hawk.openapi` writes an OpenAPI spec from every discovered Hawk facade
(`json_api: false` resources are omitted by `Hawk.OpenApi.spec/2`), so the spec
stays in sync with the resources that actually exist — no hand-maintained list
to drift:

```bash
mix hawk.openapi -o tmp/openapi.json --title "My API" --version 1.0.0 \
  --path-prefix /api/v1
mix hawk.openapi MyApp.Courses -o spec.json --title "My API"   # override discovery
mix hawk.openapi -o spec.json --title "My API" --license "Apache-2.0" \
  --license-url "https://www.apache.org/licenses/LICENSE-2.0"
```

`--title` is required: Hawk is a library and does not name the host app's API.
`info.license` is the host application's choice — Hawk does not pick a license
for you. Pass `--license` (and optionally `--license-url`) to render it; omit
both to leave `info.license` out of the spec.

## Testing

## Resource contract test

```elixir
defmodule MyApp.CoursesContractTest do
  use Hawk.ResourceContractCase,
    resource: MyApp.Courses,
    model: MyApp.Course
end
```

The contract test checks that JSON:API attributes, relationships,
creatable/updatable fields, reader preloads, sorts, filters, and scoped policy
filters agree with the model, reader, and policy declarations. For resources
where every exposed relationship is expected to be include/preloadable, call
`Hawk.ResourceContract.validate!/3` with `require_relationship_preloads: true`.

## JSON:API controller contract test

```elixir
defmodule MyAppWeb.CoursesControllerTest do
  use Hawk.JsonApiControllerCase,
    controller: MyAppWeb.CoursesController,
    resource: MyApp.Courses,
    model: MyApp.Course,
    repo: MyApp.Repo

  authorities do
    school_id = "00000000-0000-0000-0000-000000000007"
    teacher_id = "00000000-0000-0000-0000-000000000012"

    %{
      school_admin: Hawk.Authority.new(:school_admin, "00000000-0000-0000-0000-000000000001", scopes: %{school_id: school_id}),
      teacher: Hawk.Authority.new(:teacher, teacher_id, scopes: %{school_id: school_id, teacher_id: teacher_id})
    }
  end

  pre_sample authorities do
    %{
      school: %MyApp.School{id: authorities.school_admin.scopes.school_id},
      teacher: %MyApp.Teacher{id: authorities.teacher.identity, school_id: authorities.teacher.scopes.school_id}
    }
  end

  sample _authorities, known, index do
    %MyApp.Course{
      id: "00000000-0000-0000-0000-00000000000#{index}",
      title: "Course #{index}",
      school_id: known.school.id,
      teacher_id: known.teacher.id
    }
  end

  test "specific business rule still fits beside the generated matrix" do
    item_1 = generate_sample(1)
    item_2 = generate_sample(2)

    assert item_1.school_id == item_2.school_id
  end
end
```

The generated matrix exercises each configured authority against `index`,
paginated `index`, `show`, `create`, `update`, and `delete`. `:public` is always
included even when not listed in `authorities`, and its expected result comes
from the resource policy. Expected access is derived from the resource reader
and policy, while mutation payloads are built from JSON:API examples unless
`create_params` / `update_params` are supplied.

Controller cases define authorities and samples with small DSL blocks:

- `authorities do ... end` returns a map of named `Hawk.Authority` values. Hawk
  still adds `:public` automatically when omitted.
- `pre_sample(authorities) do ... end` optionally builds shared context once,
  such as parent records. The default returns `%{}`.
- `sample(authorities, known, index) do ... end` builds deterministic resource
  samples from the authorities and known context. This callback is required; if
  it is missing, Hawk raises a clear error explaining which function to add.

The matrix uses the generated samples for collection and pagination coverage,
and `sample_model()` — the first generated sample — for show/update/delete. The
default generated collection size is 3; only pass `sample_count:` when a
resource needs a larger collection.

Specific business-rule tests can call `generate_sample(index)` or
`generate_samples(count)` directly. These helpers reuse the same authorities,
`pre_sample`, and `sample` definitions as the generated matrix. `pre_sample` is
cached per test process, so it also works when it creates real PostgreSQL data
through fixtures or factories and several generated samples need to share those
records.

## Formatting

Applications should import Hawk's formatter settings so the DSL stays tidy:

```elixir
# .formatter.exs
[
  import_deps: [:hawk],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
```
