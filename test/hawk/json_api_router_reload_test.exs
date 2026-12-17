defmodule Hawk.JsonApiRouterReloadTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "policy edits recompile ordinary and alias routers in a running VM", %{tmp_dir: tmp_dir} do
    File.mkdir_p!(Path.join(tmp_dir, "lib"))

    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule Reload.MixProject do
      use Mix.Project
      def project, do: [app: :hawk_router_reload, version: "0.1.0", prune_code_paths: false]
    end
    """)

    File.write!(Path.join(tmp_dir, "lib/resource.ex"), """
    defmodule Reload.Resource do
      def __hawk_resource__(:policy), do: Reload.Policy
      def __hawk_resource__(key), do: Videdal.CourseCatalog.__hawk_resource__(key)
    end

    defmodule Reload.Alias do
      def __hawk_alias__ do
        %{resource: Reload.Resource, adapter: Videdal.CourseCatalog.JsonApi}
      end
    end
    """)

    File.write!(Path.join(tmp_dir, "lib/router.ex"), """
    defmodule Reload.Router do
      use Phoenix.Router
      import Hawk.JsonApi.Router
      hawk_json_api(Reload.Resource, Videdal.Controllers.CourseCatalogController)
    end

    defmodule Reload.AliasRouter do
      use Phoenix.Router
      import Hawk.JsonApi.Router
      hawk_json_api_alias(Reload.Alias, Videdal.Controllers.CourseCatalogController)
    end
    """)

    File.write!(Path.join(tmp_dir, "check.exs"), ~S'''
    ExUnit.start(autorun: false)
    import ExUnit.Assertions
    Mix.start()

    Mix.Project.in_project(:hawk_router_reload, File.cwd!(), fn _ ->
      # Keep the same VM and only edit the policy, as in a Phoenix reload.
      for declaration <- ["write(roles: [:system])", "write(:never)", "write(roles: [:system])"] do
        File.write!("lib/policy.ex", """
        defmodule Reload.Policy do
          use Hawk.Policy
          read do
            role(:system, :all)
          end
          #{declaration}
        end
        """)

        Mix.Task.clear()
        Mix.Task.run("compile")

        expected = Hawk.JsonApi.Routes.routes(Reload.Resource)
        expected_methods = Enum.map(expected, & &1.method)
        writable? = declaration != "write(:never)"
        assert (:post in expected_methods) == writable?
        assert (:patch in expected_methods) == writable?
        assert (:delete in expected_methods) == writable?

        for router <- [Reload.Router, Reload.AliasRouter] do
          assert Enum.map(router.__routes__(), &{&1.verb, &1.path}) ==
                   Enum.map(expected, &{&1.method, &1.path})
        end

        spec = Hawk.OpenApi.spec([Reload.Resource], title: "Reload test")
        assert Map.has_key?(spec.paths["/course-catalog"], :post) == writable?
        assert Map.has_key?(spec.paths["/course-catalog/{id}"], :patch) == writable?
        assert Map.has_key?(spec.paths["/course-catalog/{id}"], :delete) == writable?
      end
    end)

    IO.puts("Policy reload checks passed")
    ''')

    run_check!(tmp_dir, "Policy reload checks passed")
  end

  @tag :tmp_dir
  test "adapter edits recompile ordinary and alias routers in a running VM", %{tmp_dir: tmp_dir} do
    File.mkdir_p!(Path.join(tmp_dir, "lib"))

    File.write!(Path.join(tmp_dir, "mix.exs"), """
    defmodule AdapterReload.MixProject do
      use Mix.Project
      def project, do: [app: :hawk_adapter_reload, version: "0.1.0", prune_code_paths: false]
    end
    """)

    File.write!(Path.join(tmp_dir, "lib/resource.ex"), """
    defmodule AdapterReload.Resource do
      # Like Hawk.Resource, name the adapter without an alias reference, so the
      # facade itself creates no dependency on it.
      def __hawk_resource__(:json_api), do: :"Elixir.AdapterReload.JsonApi"
      def __hawk_resource__(key), do: Videdal.CourseCatalog.__hawk_resource__(key)
    end

    defmodule AdapterReload.Alias do
      def __hawk_alias__ do
        %{resource: AdapterReload.Resource, adapter: :"Elixir.AdapterReload.JsonApi"}
      end
    end
    """)

    File.write!(Path.join(tmp_dir, "lib/router.ex"), """
    defmodule AdapterReload.Router do
      use Phoenix.Router
      import Hawk.JsonApi.Router
      hawk_json_api(AdapterReload.Resource, Videdal.Controllers.CourseCatalogController)
    end

    defmodule AdapterReload.AliasRouter do
      use Phoenix.Router
      import Hawk.JsonApi.Router
      hawk_json_api_alias(AdapterReload.Alias, Videdal.Controllers.CourseCatalogController)
    end
    """)

    File.write!(Path.join(tmp_dir, "check.exs"), ~S'''
    ExUnit.start(autorun: false)
    import ExUnit.Assertions
    Mix.start()

    Mix.Project.in_project(:hawk_adapter_reload, File.cwd!(), fn _ ->
      # Keep the same VM and only edit the adapter, as in a Phoenix reload.
      for {type, operations} <- [
            {"course-catalog", nil},
            {"course-catalog", [:index, :show]},
            {"course-catalog", nil},
            {"renamed-catalog", nil}
          ] do
        declaration = if operations, do: "operations(#{inspect(operations)})", else: ""

        File.write!("lib/json_api.ex", """
        defmodule AdapterReload.JsonApi do
          use Hawk.JsonApi.Resource
          type(#{inspect(type)})
          #{declaration}
          attribute(:title, [])
          relationship(:teacher, [])
        end
        """)

        # This VM loads Hawk compiled for :test, which memoizes adapter
        # metadata. Development builds do not, so clear it to match them.
        for {{{Hawk.JsonApi.Schema, :metadata}, _module} = key, _value} <- :persistent_term.get() do
          :persistent_term.erase(key)
        end

        Mix.Task.clear()
        Mix.Task.run("compile")

        expected = Hawk.JsonApi.Routes.routes(AdapterReload.Resource)
        actions = Enum.map(expected, & &1.action)
        assert (actions -- [:index, :show] == []) == (operations != nil)
        assert hd(expected).path == "/" <> type

        for router <- [AdapterReload.Router, AdapterReload.AliasRouter] do
          assert Enum.map(router.__routes__(), &{&1.verb, &1.path}) ==
                   Enum.map(expected, &{&1.method, &1.path})
        end
      end
    end)

    IO.puts("Adapter reload checks passed")
    ''')

    run_check!(tmp_dir, "Adapter reload checks passed")
  end

  # Run Mix in a separate VM so this temporary project cannot affect the
  # application's compiler state or other concurrently running tests.
  defp run_check!(tmp_dir, message) do
    elixir = :elixir |> :code.lib_dir() |> Path.join("../../bin/elixir") |> Path.expand()
    code_paths = Enum.flat_map(:code.get_path(), &["-pa", Path.expand(List.to_string(&1))])

    {output, status} =
      System.cmd(elixir, code_paths ++ ["check.exs"],
        cd: tmp_dir,
        env: [{"MIX_ENV", "dev"}, {"MIX_BUILD_PATH", nil}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ message
  end
end
