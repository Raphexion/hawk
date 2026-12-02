# Contributing

[Back to Hawk](../README.md#guides)

## Changelog requirement

Every substantial change to Hawk should include a corresponding entry in
[`CHANGELOG.md`](../CHANGELOG.md), under `Unreleased` until the next release.
Include user-visible additions, behavior changes, and important fixes; small
internal-only edits may be omitted.

## Compile-time contracts and runtime lookup

Hawk macros generate stable entrypoints, not snapshots of sibling metadata. The
safe boundary is: bake module references and explicit local options; call
functions to read sibling metadata when the generated code runs.

That means:

- `Hawk.LiveView` generated helpers pass the resource facade and explicit local
  options. Runtime helpers read `resource.__hawk_resource__(:live_view)` and
  `__hawk_live_view__/0` when assigning tables, fields, forms, and default
  assign names.
- `<Resource>.action/4` is the only facade action entrypoint. It resolves the
  current `Actions` module metadata and dispatches by name at runtime; facades
  do not generate one public function per action.
- JSON:API controllers generate a stable `hawk_action/2` function and let
  runtime dispatch decide whether an action exists.

## Rule for Hawk contributors

When a macro-generated function consumes sibling metadata, **bake how to ask,
not the answer**. `Macro.escape/1` is fine for values owned by the macro call
itself, such as literal options or a DSL block compiled into the same module. It
is not fine for metadata owned by another sibling module, such as
`__hawk_live_view__/0`, `__hawk_actions__/0`, or `__hawk_json_api__/0`.
