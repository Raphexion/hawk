defmodule Hawk.CompileDependencyTest do
  # Hawk's macros name models, resource facades, repos and policies that the
  # generated code only calls at runtime. Expanding those aliases in module
  # body context made each one a compile-time dependency, and compile-time
  # dependencies are transitive over the runtime graph: in an app where models
  # point at each other's resources, editing one resource recompiled them all.
  #
  # These tests compile fixtures under a tracer and assert the referenced
  # modules are reached at runtime only (or through `require`, an export
  # dependency, where the macro reads the module while compiling).
  use ExUnit.Case, async: false

  defmodule Probe do
    @moduledoc false

    # `@after_compile` hook: report what the module's lexical tracker
    # recorded, which is what Mix uses to decide what to recompile.
    def __after_compile__(env, _bytecode) do
      {compile, exports, _runtime, _} = Kernel.LexicalTracker.references(env.lexical_tracker)
      send(:hawk_compile_dependency_test, {:references, compile, exports})
    end
  end

  setup do
    Process.register(self(), :hawk_compile_dependency_test)
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, false) end)
  end

  # Compiles the given modules, each with the probe attached, and returns the
  # modules they depend on at compile time and through `require` (exports).
  defp references(source) do
    source = String.replace(source, ~r/^defmodule (.+) do$/m, "defmodule \\1 do\n  @after_compile #{inspect(Probe)}")
    modules = Code.compile_string(source)

    Enum.reduce(modules, %{compile: MapSet.new(), exports: MapSet.new()}, fn _module, acc ->
      assert_receive {:references, compile, exports}

      %{
        compile: MapSet.union(acc.compile, MapSet.new(compile)),
        exports: MapSet.union(acc.exports, MapSet.new(exports))
      }
    end)
  end

  test "the probe sees a compile-time reference" do
    %{compile: compile} =
      references("""
      defmodule Hawk.CompileDependencyTest.Control do
        @source Videdal.Course.__schema__(:source)
        def source, do: @source
      end
      """)

    assert Videdal.Course in compile
  end

  test "a model names its associated resource at runtime" do
    %{compile: references} =
      references("""
      defmodule Hawk.CompileDependencyTest.Lesson do
        use Hawk.Model

        model "compile_dependency_lessons" do
          field :title, :string
          belongs_to :course, Videdal.Course, resource: Videdal.Courses
          belongs_to :school, Videdal.School, policy: Videdal.Schools.Policy, reader: Videdal.Schools.Reader
        end
      end
      """)

    refute Videdal.Courses in references
    refute Videdal.Schools.Policy in references
    refute Videdal.Schools.Reader in references

    assert apply(Hawk.CompileDependencyTest.Lesson, :__hawk_association_policy__, [:course]) ==
             {:ok, Videdal.Courses.Policy}

    assert apply(Hawk.CompileDependencyTest.Lesson, :__hawk_association_reader__, [:school]) ==
             {:ok, Videdal.Schools.Reader}
  end

  test "a resource facade, reader and writer name their modules at runtime" do
    %{compile: references, exports: exports} =
      references("""
      defmodule Hawk.CompileDependencyTest.Lessons.Reader do
        use Hawk.Reader.Resource, repo: Videdal.Repo, schema: Videdal.Course, policy: Videdal.Courses.Policy

        filter(:id)
      end

      defmodule Hawk.CompileDependencyTest.Lessons.Writer do
        use Hawk.Writer.Resource, model: Videdal.Course, repo: Videdal.Repo, policy: Videdal.Courses.Policy

        create do
          cast([:title])
        end

        update do
          cast([:title])
        end

        delete do
        end
      end

      defmodule Hawk.CompileDependencyTest.Lessons do
        use Hawk.Resource,
          model: Videdal.Course,
          reader: Videdal.Courses.Reader,
          json_api: Videdal.Courses.JsonApi,
          live_view: Videdal.Courses.LiveView
      end
      """)

    for module <- [
          Videdal.Course,
          Videdal.Repo,
          Videdal.Courses.Policy,
          Videdal.Courses.Reader,
          Videdal.Courses.JsonApi,
          Videdal.Courses.LiveView
        ] do
      refute module in references, "#{inspect(module)} became a compile-time dependency"
    end

    # They validate the model while compiling, so they still recompile when its
    # struct or exports change, without inheriting everything it references.
    assert Videdal.Course in exports

    assert apply(Hawk.CompileDependencyTest.Lessons, :__hawk_resource__, [:model]) == Videdal.Course
    assert apply(Hawk.CompileDependencyTest.Lessons.Reader, :schema, []) == Videdal.Course
  end

  for {description, declaration, option} <- [
        {"module attributes", "@model Videdal.Course", "@model"},
        {"module expressions", "", "Module.concat(Videdal, Course)"}
      ] do
    test "readers accept #{description} as schemas" do
      %{exports: exports} =
        references("""
        defmodule Hawk.CompileDependencyTest.ConfiguredReader do
          #{unquote(declaration)}
          use Hawk.Reader.Resource,
            repo: Videdal.Repo,
            schema: #{unquote(option)},
            policy: Videdal.Courses.Policy

          filter(:id)
        end
        """)

      assert Videdal.Course in exports
      assert apply(Hawk.CompileDependencyTest.ConfiguredReader, :schema, []) == Videdal.Course
    end

    test "writers accept #{description} as models" do
      %{exports: exports} =
        references("""
        defmodule Hawk.CompileDependencyTest.ConfiguredWriter do
          #{unquote(declaration)}
          use Hawk.Writer.Resource,
            repo: Videdal.Repo,
            model: #{unquote(option)},
            policy: Videdal.Courses.Policy

          create do
            cast([:title])
          end
        end
        """)

      assert Videdal.Course in exports

      changeset =
        apply(Hawk.CompileDependencyTest.ConfiguredWriter, :change_create, [
          %{"title" => "History"},
          Hawk.Authority.system()
        ])

      assert %Videdal.Course{} = changeset.data
      assert Ecto.Changeset.get_change(changeset, :title) == "History"
    end
  end

  test "controllers and LiveViews name their resource at runtime" do
    %{compile: references} =
      references("""
      defmodule Hawk.CompileDependencyTest.CoursesController do
        use Hawk.JsonApi.Controller, resource: Videdal.Courses
      end

      defmodule Hawk.CompileDependencyTest.CourseLive do
        use Hawk.LiveView, resource: Videdal.Courses
      end

      defmodule Hawk.CompileDependencyTest.WorkspaceLive do
        use Hawk.LiveView.Page, resources: [courses: [resource: Videdal.Courses]]
      end
      """)

    refute Videdal.Courses in references
    refute Videdal.Course in references
  end
end
