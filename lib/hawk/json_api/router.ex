defmodule Hawk.JsonApi.Router do
  @moduledoc """
  Router macro adapter for Hawk JSON:API resource route specs.

  `import Hawk.JsonApi.Router` inside a Phoenix router and call
  `hawk_json_api/3` to emit ordinary router DSL calls (`get/3`, `post/3`,
  `patch/3`, `delete/3`) from `Hawk.JsonApi.Routes`. Globally read-only
  resources omit mutation and custom-action routes based on `write(:never)`;
  role-scoped write policies retain them. Policy changes recompile consuming
  routers, including during Phoenix development code reloads.

  ## Example

      defmodule MyAppWeb.Router do
        use MyAppWeb, :router
        import Hawk.JsonApi.Router

        scope "/api/v1", MyAppWeb do
          hawk_json_api(Videdal.Courses, CoursesController)
        end
      end

  The controller must define a clause for each action the resource exposes
  (e.g. `index/2`, `show/2`); otherwise this macro raises at compile time.
  """

  alias Hawk.JsonApi.Routes

  @doc """
  Emits Phoenix router calls for every route in the resource's spec.

  ## Options

    * `:path_prefix` — passed through to `Hawk.JsonApi.Routes.routes/2`.
  """
  defmacro hawk_json_api(resource, controller, opts \\ []) do
    env = __CALLER__
    resource = Macro.expand(resource, env)
    controller = Macro.expand(controller, env)
    opts = Macro.expand(opts, env)
    track_policy_dependency!(resource, env)
    track_actions_dependency!(resource, env)
    track_adapter_dependency!(Macro.compile_apply(resource, :__hawk_resource__, [:json_api], env), env)
    routes = Routes.routes(resource, opts)

    validate_controller!(controller, routes)

    routes
    |> Enum.map(&quote_route(controller, &1))
    |> then(fn quoted_routes ->
      quote do
        (unquote_splicing(quoted_routes))
      end
    end)
  end

  @doc "Emits all routes in a shared `Hawk.JsonApi.Registry` using the given options."
  defmacro hawk_json_api_registry(registry, opts \\ []) do
    registry = Macro.expand(registry, __CALLER__)
    Code.ensure_compiled!(registry)
    entries = Macro.compile_apply(registry, :__hawk_json_api_registry__, [], __CALLER__)

    routes =
      Enum.map(entries, fn {resource, controller} ->
        quote do
          require Hawk.JsonApi.Router
          Hawk.JsonApi.Router.hawk_json_api(unquote(resource), unquote(controller), unquote(opts))
        end
      end)

    quote do
      (unquote_splicing(routes))
    end
  end

  @doc "Emits routes for a declarative alternate JSON:API presentation."
  defmacro hawk_json_api_alias(alias_module, controller, opts \\ []) do
    env = __CALLER__
    alias_module = Macro.expand(alias_module, env)
    controller = Macro.expand(controller, env)
    opts = Macro.expand(opts, env)
    Code.ensure_compiled!(alias_module)
    %{resource: resource, adapter: adapter} = Macro.compile_apply(alias_module, :__hawk_alias__, [], env)
    track_policy_dependency!(resource, env)
    track_actions_dependency!(resource, env)
    track_adapter_dependency!(adapter, env)
    routes = Routes.alias_routes(alias_module, opts)
    validate_controller!(controller, routes)

    routes
    |> Enum.map(&quote_route(controller, &1))
    |> then(fn quoted_routes -> quote do: (unquote_splicing(quoted_routes)) end)
  end

  @doc """
  Emits a generated GET route for a Hawk query returning a resource collection.
  """
  defmacro hawk_query(path, query, opts \\ []) do
    env = __CALLER__
    query = Macro.expand(query, env)
    opts = Macro.expand(opts, env)
    public? = Keyword.get(opts, :public, false)
    private = Macro.escape(%{hawk_query: query, hawk_public?: public?})

    validate_query_route!(query)

    quote do
      get(unquote(path), Hawk.JsonApi.QueryController, :index, private: unquote(private))
    end
  end

  defp validate_query_route!(query) do
    case Code.ensure_compiled(query) do
      {:module, ^query} ->
        Hawk.Query.validate!(query, :strict)

      _other ->
        :ok
    end
  end

  defp track_actions_dependency!(resource, env) do
    case Macro.compile_apply(resource, :__hawk_resource__, [:actions], env) do
      module when is_atom(module) and module not in [nil, false] ->
        Code.ensure_compiled!(module)
        Macro.compile_apply(module, :__info__, [:functions], env)

      _other ->
        :ok
    end
  end

  # Routes read the adapter (type, operations) inside this macro. Hawk.Resource
  # names adapters by convention, as plain atoms that Mix does not track, so
  # without this an adapter edit leaves the router's routes stale.
  defp track_adapter_dependency!(adapter, env) when is_atom(adapter) and adapter not in [nil, false] do
    Code.ensure_compiled!(adapter)
    Macro.compile_apply(adapter, :__info__, [:functions], env)
  end

  defp track_adapter_dependency!(_no_adapter, _env), do: :ok

  defp track_policy_dependency!(resource, env) do
    Code.ensure_compiled!(resource)
    policy = Macro.compile_apply(resource, :__hawk_resource__, [:policy], env)
    Code.ensure_compiled!(policy)

    # Route specs are evaluated inside this macro, so their dynamic policy
    # calls are invisible to Mix's dependency tracker. Track even custom
    # policies without __hawk_policy__/0: adding that metadata changes routes.
    Macro.compile_apply(policy, :__info__, [:functions], env)
  end

  defp validate_controller!(controller, routes) do
    Code.ensure_compiled(controller)

    Enum.each(routes, fn route ->
      unless function_exported?(controller, route.controller_action, 2) do
        raise ArgumentError,
              "Hawk JSON:API router controller #{inspect(controller)} must define #{route.controller_action}/2 for #{route.method} #{route.path}"
      end
    end)
  end

  defp quote_route(controller, route) do
    quote do
      unquote(route.method)(
        unquote(route.path),
        unquote(controller),
        unquote(route.controller_action)
      )
    end
  end
end
