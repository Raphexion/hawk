# LiveView

[Back to Hawk](../README.md#guides)

## LiveView adapter

LiveView exposure belongs in a sibling adapter too. Hawk handles data plumbing;
your templates still own the markup.

```elixir
defmodule MyApp.Courses.LiveView do
  use Hawk.LiveView.Resource

  as(:course)
  plural_as(:courses)

  index do
    filter(:teacher_id)
    search(:title, operator: :ilike)
    sort(:id)
    sort(:title)

    table do
      column(:title, label: "Course")
      column(:registration_state)
      column(:teacher_name, label: "Teacher", source: [:teacher, :name])
    end
  end

  show do
    field(:title)
    field(:registration_state, label: "State")
    field(:teacher_name, label: "Teacher", source: [:teacher, :name])
  end

  create_form do
    field(:title, label: gettext("Course"))
    field(:teacher_id, label: dgettext("courses", "Teacher"))
  end

  update_form do
    field(:title, label: gettext("Course"))
  end
end
```

`use Hawk.LiveView, resource: MyApp.Courses` reads `as` and `plural_as` from
the LiveView adapter when present, then falls back to model-based convention.
The default `"hawk:validate"`, `"hawk:save"`, and `"hawk:delete"` event
handlers are generated from the writer sibling (which is always present); a
read-only resource keeps the writer and refuses writes in its policy, so the
handlers exist but never persist. Show pages can load by natural keys when the
reader declares the filter:

```elixir
socket = CourseLive.assign_show(socket, authority, short_id, lookup: :short_id)
```

LiveView index params are caller-provided narrowing/presentation only;
pass them as `params: %{"filter" => ..., "search" => ..., "sort" => ..., "page" => ...}`
to `assign_index/3`. Hawk accepts only filters/searches/sorts declared in the
LiveView adapter and validated against the Reader. Search declarations can turn a
text field into an `:ilike` filter, so `%{"search" => %{"title" => "histo"}}`
becomes `%{title: {:ilike, "%histo%"}}`. Sort and search changes reset the page
number to `1`; page changes keep the current query state. Policies remain the
security boundary and are shared with JSON:API reads.

### Preloads are declared by `source:` paths

A `column` or `field` (index and show) accepts a `source:` path to reach a
field through an association: `column(:teacher_name, source: [:teacher, :name])`.
The LiveView adapter declares the shape; the reader owns loading (it must
`preload` the association); `mix hawk.validate` enforces that every association a
`source:` path reaches is a declared reader preload — the same invariant that
holds reader preloads to JSON:API relationships, applied to the LiveView
adapter. `assign_index` and `assign_show` derive the preloads from the adapter,
so there is no runtime `preloads:` option to keep in sync; the caller-supplied
`preloads:` opt is rejected.

A single-element path (`field(:students, source: [:students])`) declares a
whole association to preload and display (typically a collection the template
iterates). After loading, Hawk verifies declared source-path associations are
actually available before rendering. If the role can never read the associated
resource, Hawk raises a targeted LiveView error that names the field, source
path, associated resource, and role. If the role can read that resource but not
this record, because it is soft-deleted or outside the role's scope, the field is
blank: `field_value/2` passes `nil` to the field's `:format` function, and a
template that reads the association directly must handle `nil`.

A deeper path whose leaf is an association
(`field(:grades, source: [:grades, :student])`) produces a nested preload
(`grades: [:student]`) for a collection whose elements reach their own
associations.

Form fields (`create_form`/`update_form`) do not accept `source:` paths — they
bind to root-model attrs the writer casts, mirroring JSON:API's
writable-`belongs_to`→FK rule. A read-only display beside a form uses a `show`
field, not a form field.

## LiveView helpers

For simple single-resource pages:

```elixir
defmodule MyAppWeb.CourseIndexLive do
  use Hawk.LiveView,
    resource: MyApp.Courses
end
```

When `resource:` is a `Hawk.Resource` facade, Hawk infers the singular/plural assign names from the model (from the LiveView adapter `as`/`plural_as` when declared, else the model name). Pass `as:`/`plural_as:` only to override those inferred names.

This provides helpers such as `assign_index/3`, `assign_show/4`, keyed form
helpers such as `assign_new_form/2`, and default `"hawk:validate"`,
`"hawk:save"`, and `"hawk:delete"` event handlers. The form handlers route live
validation and persistence through the writer boundary and map errors into
LiveView-friendly assigns.

A boring generated form can stay almost empty:

```elixir
defmodule MyAppWeb.CourseLive do
  use MyAppWeb, :live_view

  use Hawk.LiveView,
    resource: MyApp.Courses

  def mount(_params, _session, socket) do
    {:ok, assign_new_form(socket, current_authority(socket))}
  end
end
```

```heex
<.form for={@course_form} phx-change="hawk:validate" phx-submit="hawk:save">
  <.input field={@course_form[:title]} />
  <.button>Save</.button>
</.form>
```

When the app needs custom flow, keep Hawk's helpers and own the events:

```elixir
defmodule MyAppWeb.CourseLive do
  use MyAppWeb, :live_view

  use Hawk.LiveView,
    resource: MyApp.Courses,
    events: false

  def mount(_params, _session, socket) do
    {:ok, assign_new_form(socket, current_authority(socket))}
  end

  def handle_event("hawk:validate", params, socket), do: hawk_validate(params, socket)

  def handle_event("hawk:save", params, socket) do
    hawk_save(params, socket,
      on_success: fn socket, course ->
        push_patch(socket, to: ~p"/courses/#{course.id}")
      end
    )
  end
end
```

For richer workspace pages that coordinate related resources:

```elixir
defmodule MyAppWeb.CourseWorkspaceLive do
  use Hawk.LiveView.Page,
    resources: [
      course: [resource: MyApp.Courses],
      students: [resource: MyApp.Students],
      grades: [resource: MyApp.Grades]
    ],
    sections: [
      basics: [label: "Basics", path: "/courses/:id"],
      students: [label: "Students", path: "/courses/:id/students"],
      grades: [label: "Grades", path: "/courses/:id/grades"]
    ]
end
```

`hawk_page_sections/0` exposes `%{id:, label:, path:}` maps for app-owned
workspace/tab navigation. Hawk owns the metadata; your LiveView owns the markup.

Then load the page with per-resource read specs:

```elixir
CourseWorkspaceLive.assign_page(socket, authority,
  course: {:one, filter: %{id: course_id}, preloads: [:teacher]},
  students: {:all, filter: %{school_id: school_id}},
  grades: {:all, filter: %{course_id: course_id}, preloads: [:student]}
)
```

Each resource still goes through its own reader and policy. The page helper just
composes the reads and shared mutation events; it does not create a new bypass
around Hawk's authorization model.

For a composed page that should react to writes, add the optional coordinator:

```elixir
def handle_info(%Hawk.PubSub.Event{} = event, socket) do
  case Hawk.LiveView.Composed.refresh(socket, MyAppWeb.CourseWorkspaceLive, event) do
    {:ok, %{key: :course, value: course}} ->
      {:noreply, assign(socket, :course, course)}

    {:ok, %{key: :grades, value: grades}} ->
      {:noreply, stream(socket, :grades, grades, reset: true)}

    {:ok, %{value: :not_found}} ->
      {:noreply, assign(socket, :course, nil)}

    {:ignore, _reason} ->
      {:noreply, socket}
  end
end
```

Call `Hawk.LiveView.Composed.subscribe(socket, MyAppWeb.CourseWorkspaceLive)`
after assigning the page's routing context. The coordinator uses the resources
declared by `Hawk.LiveView.Page`, re-reads through the page authority and saved
filters, and returns typed results. It does not mutate assigns, manage streams,
or include models in notifications; those remain application concerns.

When the resource writer exposes form changeset helpers, `use Hawk.LiveView`
also generates keyed form helpers:

```elixir
socket = CourseLive.assign_new_form(socket, authority)
socket = CourseLive.assign_edit_form(socket, course, authority)
```

These assign `:course_form` and `:course_form_fields` by default and track form
state under `:hawk_form_states`. `create_form` fields are assigned for new forms;
`update_form` fields are assigned for edit forms. Read-only/admin display forms can use
`assign_read_form(socket, course)`; it assigns the update-form fields when present,
falls back to show fields, and records `mode: :read` without generating save or
validation behavior. Label metadata can use
`gettext("...")` or `dgettext("domain", "...")` descriptors without translating
at compile time. Hawk does not own UI translation; by default `hawk_field_label/1`
returns the descriptor's message id or a humanized field name. Apps that want a
shared resolver can opt in with a small label module:

```elixir
defmodule MyAppWeb.HawkLabels do
  import MyAppWeb.Gettext

  def field_label({:gettext, msgid}), do: gettext(msgid)
  def field_label({:dgettext, domain, msgid}), do: dgettext(domain, msgid)
end

use Hawk.LiveView,
  resource: MyApp.Courses,
  label_resolver: MyAppWeb.HawkLabels
```

```heex
<.input field={@course_form[field.name]} label={hawk_field_label(field)} />
```

For read/show surfaces, `hawk_field_value(model, field)` resolves `:source` and
applies optional formatter functions, so templates can keep display projections
near the LiveView adapter metadata.

Hawk also generates `hawk_validate/2` and `hawk_save/2,3`.
Default `handle_event("hawk:validate", ...)`, `handle_event("hawk:save", ...)`,
and `handle_event("hawk:delete", ...)` clauses call those helpers unless
`events: false` is set. Delete events accept only the resource `id`; authority
is resolved from the server-owned `:hawk_authority` socket assign (falling back
to public authority), never from browser event parameters. `hawk_validate/2`
rebuilds a non-persisting validation changeset through `change_create/2` or
`change_update/3`, then assigns a Phoenix `to_form(changeset, as: :course)` on a
real `Phoenix.LiveView.Socket`. `hawk_save/2` uses the same state to call
`create/2` or `update/3`; validation failures keep the keyed form assigned with
`action: :insert` or `:update`, authorization failures assign `:hawk_error`, and
successful saves assign the saved model under `:course`. Use `hawk_save/3` with
`on_success: fn socket, course -> ... end` when the app needs post-save behavior
such as navigation while still reusing Hawk's save plumbing. Form helpers
build a `Phoenix.HTML.Form` through `to_form/2` on a real
`Phoenix.LiveView.Socket`.

Known server-side values can be forced into a form without trusting hidden client
inputs:

```elixir
socket =
  CourseLive.assign_new_form(socket, authority,
    forced_attrs: %{teacher_id: current_teacher.id},
    hidden: [:teacher_id]
  )
```

`forced_attrs` are merged after client params during validation and save, so the
server value wins even if the browser submits a different `teacher_id`. `hidden`
removes fields from the assigned form-field metadata; the writer remains the
final acceptance boundary.
