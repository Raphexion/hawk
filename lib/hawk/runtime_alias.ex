defmodule Hawk.RuntimeAlias do
  @moduledoc false

  # Hawk's macros receive module aliases (a model, a resource facade, a repo,
  # a policy) that the generated code only names: it calls them from function
  # bodies at runtime. Expanding such an alias with `Macro.expand/2` in module
  # body context records a compile-time dependency, and compile-time
  # dependencies are transitive over the runtime graph. In an app where models
  # point at each other's resources, one edit then recompiles every resource.
  #
  # `expand/2` expands the alias as if inside a function, the way Ecto expands
  # association queryables, so the reference is tracked as runtime only. A
  # macro that also reads the module while compiling (to validate a schema)
  # should emit `require` for it instead: an export dependency recompiles the
  # caller when the module's struct or exports change, without being transitive.

  @doc false
  @spec expand(Macro.t(), Macro.Env.t()) :: Macro.t()
  def expand(ast, %Macro.Env{} = env),
    do: Macro.expand_literals(ast, %{env | function: {:__hawk_runtime_alias__, 0}})

  @doc false
  # Quoted `require` for a module the caller reads while compiling, or nil when
  # the module is not available yet: compile-mode validation then skips it, as
  # it already does, and `mix hawk.validate` stays the authoritative check.
  @spec require_if_available(module()) :: Macro.t()
  def require_if_available(module) when is_atom(module) do
    if match?({:module, ^module}, Code.ensure_compiled(module)) do
      quote do: require(unquote(module))
    end
  end
end
