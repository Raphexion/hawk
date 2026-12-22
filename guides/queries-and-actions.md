# Queries and actions

[Back to Hawk](../README.md#guides)

## Queries

Queries are Hawk's read-side extension point for derived resource collections
that are not honest CRUD filters. The current Query API declares a source
resource, its own read policy, and the small filter surface it can expose. It
can fetch an authorized page by intersecting the Query policy with the source
resource Reader policy. A constrained rank can order that source-backed page
using source Reader sort keys plus an identity tie-breaker. Query routes render
that source resource collection through Hawk's normal JSON:API document path,
without an application controller. Broader collection features are added by
later Query phases after the authorized-root contract is stable.

```elixir
defmodule MyApp.SimilarCourses.Policy do
  use Hawk.Policy

  read do
    role(:public, :all)
    role(:school_admin, scopes: [:school_id])
  end
end

defmodule MyApp.SimilarCourses do
  use Hawk.Query,
    name: :similar_courses,
    source: MyApp.Courses,
    transaction: true,
    pagination: :offset

  query_param(:source_course_id,
    required: true,
    source_filter: :similar_to_course_id
  )

  filter(:school_id)
  rank(:similarity, source_scope: :similarity_order, tie_breaker: :id)

  def cast_params(params), do: {:ok, params}

  def prepare(repo, params, context) do
    # Optional transaction-local setup when `transaction: true` is declared.
    :ok
  end
end
```

The Query policy is separate from the source resource policy. It controls who
may run the capability; the source resource policy still controls which rows of
the source resource are visible. Query policy scopes, static filters, and caller
filters must map to filters declared by the Query, and Query filters must map to
filters declared by the source Reader. `query_param/2` declares Query-owned
inputs under `query[...]`; required params return a safe `400` when missing, and
present params can be mapped directly into source Reader filters with
`:source_filter` so the source Reader does not need a synthetic query-active
filter or side channel. Use `source_filter: false` for declared params that are
only consumed by `cast_params/1`, `prepare/3`, or a source Reader rank scope.
`cast_params/1` remains the Query-owned validation/cast hook before mapped params
become source filters. A Query can declare one deterministic rank using source
Reader sort keys plus an identity tie-breaker, or
select a named source Reader rank scope for derived ordering that is not a public
source sort. Reader rank scopes run after authorization/filtering and before
pagination, receive the cast Query params and request opts, and ordinary source
reads do not select them unless a Query asks for one. If `transaction: true` is
declared, optional `prepare/3` runs inside the Hawk-owned transaction before the
source page, count, and preload work. `mix hawk.validate` discovers both
resources and queries and reports their counts separately.

Expose a resource-result Query with Hawk's generated GET adapter. JSON:API
collection parameters keep their normal names (`filter`, `include`, `fields`,
`page`); Query-owned domain parameters live under `query[...]`, are checked for
required declarations, and are passed to `cast_params/1`. Queries use numbered
pages: follow `meta.page.has_more` with `page[number]`. They emit no
`next_cursor` and reject `page[after]`. The router macro emits
the route even if the Query module is not compiled yet; strict validation still
runs when the Query executes and through `mix hawk.validate`.

```elixir
import Hawk.JsonApi.Router

hawk_query "/similar-courses", MyApp.SimilarCourses, public: true
```

## Actions

Optional imperative actions live beside `Reader` and `Writer` in `Actions.ex`.
`Actions` is an orchestration layer above them: it should compose reads and
writes through resource readers and writers, passing the caller's authority
straight through. There is no separate action-level policy.

> [!WARNING]
> Action handlers are trusted application code. Hawk dispatches the handler and
> passes its authority, but cannot enforce how the handler uses them. Authors are
> responsible for routing every protected read and write through the appropriate
> policy-aware Reader or Writer with that authority. Direct Repo calls and other
> side effects are outside Hawk's authorization guarantees.

Actions are exposed under `/-actions/` and keep command-style endpoints
separate from CRUD routes while staying JSON:API-compliant by accepting
parameters in `meta`.

```elixir
defmodule MyApp.Courses.Actions do
  use Hawk.Actions

  alias MyApp.Courses.Writer

  action "open-registration",
    doc: "Open course registration.",
    params: [
      seat_count: [type: :integer, doc: "Seats available immediately.", example: 30],
      waitlist_count: [type: :integer, doc: "Waitlist capacity.", example: 10]
    ]

  def open_registration(course, params, authority) do
    Writer.open_registration(course, params, authority)
  end
end
```

Route action requests to the generated controller `hawk_action/2` function, for
example. The resource facade dispatches through `<Resource>.action/4`; it does
not generate one public function per action.

```elixir
post "/courses/:id/-actions/:action", CourseController, :hawk_action
```

Request shape:

```json
{
  "meta": {
    "seat_count": 30,
    "waitlist_count": 10
  }
}
```

The top-level `meta` object is required, including for actions with no declared
parameters (`{"meta": {}}`). Missing or non-object `meta` returns `400`; the
OpenAPI request schema carries the same requirement.

### Describing and validating action params

A param's `:schema` is a map of OpenAPI keywords merged over the schema Hawk
generates from `:type`. The merge is shallow, so restate nested keys you keep:

```elixir
action "choose-traits",
  params: [
    keys: [
      type: {:array, :string},
      doc: "Trait keys, in order.",
      schema: %{items: %{type: "string", enum: ["brave", "curious"]}, maxItems: 3}
    ]
  ]
```

`:schema` documents the contract; Hawk does not validate params against it. The
handler validates them and reports problems with
`Hawk.MutationContext.add_param_error/4`. JSON:API renders those errors with a
`source.pointer` of `/meta/<param>`, where the client sent the value, rather
than `/data/attributes/<field>`:

```elixir
context =
  course
  |> MutationContext.update(%{}, authority)
  |> MutationContext.add_param_error(:keys, "must list at most %{count} traits", count: 3)
```

LiveView error maps key the message by the param name, like `add_error/4`.

### Two-phase actions: `build` for validate-without-commit

An action that composes multiple writers can opt into a validate phase by
declaring `build: true` (or `build: :fn_name`) in `action/2` and writing a
`build_<handler>/3` function that returns a `Hawk.Multi` of facade-call steps.
Hawk then generates `<handler>_change/3` (validate without committing) and
`<handler>_run/3` (commit) as projections of that one `build_<handler>/3`, so
the two phases cannot drift — the same shape that keeps a writer's
`change_create`/`create` in sync, lifted to a batch.

```elixir
defmodule MyApp.Courses.Actions do
  use Hawk.Actions

  alias MyApp.{Courses, Grades}

  action "submit-grade",
    doc: "Create a grade and rename the course in one transaction.",
    build: true,
    params: [
      score: [type: :integer, doc: "Numeric grade.", example: 7],
      student_id: [type: :string, doc: "Student receiving the grade."]
    ]

  def build_submit_grade(course, params, authority) do
    Hawk.Multi.new()
    |> Hawk.Multi.create(:grade, Grades, %{score: params.score, student_id: params.student_id, course_id: course.id, school_id: course.school_id}, authority)
    |> Hawk.Multi.update(:course, Courses, course, %{title: course.title <> " (graded)"}, authority)
  end
end
```

`<handler>_change/3` returns a map of step name to non-persisting changeset
(via `Hawk.Multi.to_changesets/1`); `<handler>_run/3` commits the whole batch
in one transaction (via `Hawk.Multi.execute/2`). A Multi deliberately supports
one Repo only: every resource step must use the Repo passed to `execute/3`, and
Hawk raises before execution if they differ. Application-owned `run/3` callbacks
must honor the same prerequisite because Hawk cannot inspect their side effects.
`Hawk.Actions.dispatch/5` routes a two-phase action's commit to
`<handler>_run/3` automatically.

JSON:API and LiveView share the same action: `POST /-actions/submit-grade`
commits, and `POST /-actions/submit-grade` with `dry-run: true` validates and
returns a JSON:API error document without committing. In a LiveView,
`hawk_validate_action/6` drives live form validation and `hawk_action/6`
commits, returning the full results map (every step's model) to an `on_success`
callback.

A multi containing `:action` or `:run` steps cannot be validated without
committing (their effects depend on execution), so `to_changesets/1` raises for
them. An action built around such steps is **run-only**: keep the hand-written
`<handler>/3` (no `build:`), and the LiveView validates what it can from the
underlying writers' `change_*` directly. The contract accepts that some
actions are run-only and cannot be live-validated.

## Plans

Plans are a human-in-the-loop execution mode over the existing JSON:API/Action
resource surface. An external AI composes a *proposed* batch of resource
operations for a specific problem, and a non-technical human reviews the rendered
effects and approves it before it touches production data — with the whole batch
executed atomically under the reviewer's authority, no AI in the loop at
execution.

The plan language is a sequence of resource-shaped operations (`:create`,
`:update`, `:delete`, `:action`) that the AI composes against the resource
spec (generated by `Hawk.Plans.Spec`, the resource-shaped equivalent of OpenAPI).
It can be decoded straight from JSON:

```json
[
  {"op": "create", "resource": "courses", "attrs": {"title": "Math"},
   "relationships": {"school": "<school id>", "teacher": "<teacher id>"}},
  {"op": "action", "resource": "courses", "id": "<course id>",
   "action": "close-registration", "comment": "Registration ended Friday."}
]
```

Hawk rejects anything the spec does not offer, so a plan can do no more than an
API client with the reviewer's authority. A step cannot refer to a record that
an earlier step creates; use an action for that.

### Preview, review, run

```elixir
plan = Hawk.Plan.new(Jason.decode!(json))

{:ok, %{results: results, fingerprint: fingerprint}} = Hawk.Plans.preview(plan, reviewer)
# Show the results, and store the fingerprint with the review.

case Hawk.Plans.run(plan, reviewer, fingerprint) do
  {:ok, results} -> :done
  {:error, :approval, :effects_changed, _results} -> :preview_and_review_again
  {:error, step, reason, _results} -> {:failed, step, reason}
end
```

`preview/2` executes the plan in a transaction and rolls back, so the human sees
real results. `run/3` executes it again in one transaction, all-or-nothing, and
commits only if it did the same as the preview. If the plan was edited, a record
it names was changed, or an action would now write other records, nothing is
committed: what the person approved is no longer what would happen.

Hawk compares every write that goes through a writer or
`Hawk.RepositoryBoundary`, including those inside actions. An action's direct Repo
calls are not compared, which is one more reason to keep writes behind the
boundary. Ids of new records and clock times are ignored. A rollback does not
undo side effects such as email, so send those after the commit.

Hawk owns the plan *struct*, the *spec renderer*, and the *execution invariants*
(`Hawk.Plan`, `Hawk.Plans.Spec`, `Hawk.Plans`, `Hawk.Multi`). The host app owns
plan *storage* (its own `plans` table + migration) and *plan-lifecycle auth*
(who can create/approve a plan — a product decision). This mirrors how Hawk
treats the `Repo`: Hawk does not define the `plans` table; the app provides it.

```bash
mix hawk.plans.spec -o tmp/plans.json   # generate the plan operation manifest
```
