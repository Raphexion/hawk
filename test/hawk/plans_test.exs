defmodule Hawk.PlansTest do
  use Videdal.DatabaseCase, async: true

  alias Hawk.{Authority, Plan, Plans}

  @authority Authority.system()

  describe "to_multi/2" do
    test "converts plan ops into a Hawk.Multi" do
      course = insert(:course)

      plan =
        Plan.new([
          %{op: :update, resource: "courses", id: course.id, attrs: %{title: "Science"}}
        ])

      {:ok, multi} = Plans.to_multi(plan, @authority)

      assert length(multi.steps) == 1
      [step] = multi.steps
      assert step.op == :update
      assert step.resource == Videdal.Courses
      assert step.attrs == %{title: "Science"}
    end

    test "resolves resource type strings to facades" do
      enrollment = insert(:enrollment)

      plan =
        Plan.new([
          %{op: :delete, resource: "enrollments", id: enrollment.id}
        ])

      {:ok, multi} = Plans.to_multi(plan, @authority)

      [step] = multi.steps
      assert step.op == :delete
      assert step.resource == Videdal.Enrollments
    end

    test "loads models for update/delete/action ops via the reader" do
      course = insert(:course)

      plan =
        Plan.new([
          %{op: :update, resource: "courses", id: course.id, attrs: %{title: "Science"}},
          %{op: :delete, resource: "courses", id: course.id}
        ])

      {:ok, multi} = Plans.to_multi(plan, @authority)

      assert length(multi.steps) == 2
      assert hd(multi.steps).model.id == course.id
      assert hd(multi.steps).attrs == %{title: "Science"}
    end

    test "handles action ops" do
      course = insert(:course)

      plan =
        Plan.new([
          %{op: :action, resource: "courses", id: course.id, action: "open-registration", params: %{seat_count: 2}}
        ])

      {:ok, multi} = Plans.to_multi(plan, @authority)

      [step] = multi.steps
      assert step.op == :action
      assert step.action == "open-registration"
      assert step.params == %{seat_count: 2}
    end

    test "returns error for unknown resource type" do
      plan =
        Plan.new([
          %{op: :delete, resource: "unknown-type", id: "x"}
        ])

      assert {:error, {:unknown_resource, "unknown-type"}} = Plans.to_multi(plan, @authority)
    end

    test "returns error when a member op references a missing record" do
      plan =
        Plan.new([
          %{op: :delete, resource: "courses", id: Ecto.UUID.generate()}
        ])

      assert {:error, {:not_found, "courses", _id}} = Plans.to_multi(plan, @authority)
    end
  end

  describe "to_multi/2 checks ops against the spec" do
    test "accepts decoded JSON and maps external names to fields" do
      course = insert(:course)
      teacher = insert(:teacher, school_id: course.school_id)

      ops =
        [
          %{op: :create, resource: "courses", attrs: %{title: "Math"}, relationships: %{teacher: teacher.id}},
          %{op: :update, resource: "courses", id: course.id, relationships: %{teacher: nil}, comment: "why"},
          %{op: :action, resource: "courses", id: course.id, action: "open-registration", params: %{seat_count: 2}}
        ]

      for ops <- [ops, ops |> Jason.encode!() |> Jason.decode!()] do
        assert {:ok, multi} = Plans.to_multi(Plan.new(ops), @authority)
        assert [create, update, action] = multi.steps
        assert create.attrs == %{title: "Math", teacher_id: teacher.id}
        assert update.attrs == %{teacher_id: nil}
        assert action.params == %{seat_count: 2}
      end
    end

    test "rejects what the spec does not offer" do
      id = Ecto.UUID.generate()

      for {op, message} <- [
            {%{op: :create, resource: "courses", attrs: %{school_id: id}}, ~s(unknown attribute "school_id")},
            {%{op: :create, resource: "courses", attributes: %{}}, ~s(create does not accept "attributes")},
            {%{op: :create, resource: "courses", relationships: %{grades: id}}, ~s(unknown relationship "grades")},
            {%{op: :create, resource: "courses", relationships: %{nope: id}}, ~s(unknown relationship "nope")},
            {%{op: :create, resource: "courses", relationships: %{teacher: 7}}, "must be the id"},
            {%{op: :create, resource: "courses", relationships: %{teacher: "x"}}, "valid UUID"},
            {%{op: :update, resource: "courses", attrs: %{title: "x"}}, "valid UUID"},
            {%{op: :delete, resource: "courses", id: "x"}, "valid UUID"},
            {%{op: :delete, resource: "courses"}, "valid UUID"},
            {%{op: :action, resource: "courses", id: id, action: "explode"}, "does not offer action"},
            {%{op: :action, resource: "courses", id: id}, "does not offer action"},
            {%{op: :action, resource: "courses", id: id, action: "open-registration", params: %{seats: 1}},
             ~s(unknown param "seats")},
            {%{op: :create, resource: "course-catalog"}, "does not offer create"},
            {%{op: :read, resource: "courses"}, "op must be one of"},
            {%{op: %{}, resource: "courses"}, "op must be one of"},
            {%{op: :create, resource: nil}, "resource must be"},
            {%{op: :create, resource: "courses", attrs: []}, "attrs must be an object"},
            {"create", "must be an object"}
          ] do
        assert {:error, {:invalid_op, :step_1, actual}} = Plans.to_multi(Plan.new([op]), @authority)
        assert actual =~ message
      end

      assert {:error, :empty_plan} = Plans.to_multi(Plan.new([]), @authority)
    end
  end

  describe "run/3" do
    test "commits what was previewed" do
      course = insert(:course)
      plan = Plan.new([%{op: :update, resource: "courses", id: course.id, attrs: %{title: "Science"}}])

      {:ok, %{results: previewed, fingerprint: fingerprint}} = Plans.preview(plan, @authority)
      assert previewed.step_1.title == "Science"
      assert Repo.reload!(course).title == course.title

      assert {:ok, results} = Plans.run(plan, @authority, fingerprint)
      assert Map.keys(results) == [:step_1]
      assert Repo.reload!(course).title == "Science"

      # The approval is spent: the record is no longer the one reviewed.
      assert {:error, :approval, :effects_changed, _} = Plans.run(plan, @authority, fingerprint)
    end

    test "a plan stored as JSON and new record ids still match the preview" do
      course = insert(:course)
      student = insert(:student, school_id: course.school_id)

      ops = [
        %{
          op: :create,
          resource: "courses",
          attrs: %{title: "New"},
          relationships: %{school: course.school_id, teacher: course.teacher_id}
        },
        %{
          op: :action,
          resource: "courses",
          id: course.id,
          action: "submit-grade",
          params: %{score: 7, student_id: student.id}
        }
      ]

      {:ok, %{fingerprint: fingerprint}} = Plans.preview(Plan.new(ops), @authority)
      stored = ops |> Jason.encode!() |> Jason.decode!() |> Plan.new()
      assert {:ok, %{step_1: %{title: "New"}}} = Plans.run(stored, @authority, fingerprint)
    end

    test "refuses when the plan or a named record changed" do
      course = insert(:course)
      op = %{op: :update, resource: "courses", id: course.id, attrs: %{title: "Science"}}
      {:ok, %{fingerprint: fingerprint}} = Plans.preview(Plan.new([op]), @authority)

      edited = Plan.new([%{op | attrs: %{title: "Something else"}}])
      assert {:error, :approval, :effects_changed, _} = Plans.run(edited, @authority, fingerprint)

      # Not a field the plan writes, but the reviewer decided from this record.
      Repo.update!(Ecto.Changeset.change(course, seat_count: 9))
      assert {:error, :approval, :effects_changed, _} = Plans.run(Plan.new([op]), @authority, fingerprint)
      assert Repo.reload!(course).title == course.title
    end

    test "refuses when an action would now write other records" do
      course = insert(:course, registration_state: "open", seat_count: 1)

      enroll = fn day ->
        student = insert(:student, school_id: course.school_id)

        insert(:enrollment,
          school_id: course.school_id,
          course_id: course.id,
          student_id: student.id,
          enrolled_on: day
        )
      end

      enroll.(~D[2026-01-02])
      plan = Plan.new([%{op: :action, resource: "courses", id: course.id, action: "close-registration"}])
      {:ok, %{fingerprint: fingerprint}} = Plans.preview(plan, @authority)

      late = enroll.(~D[2026-01-03])
      assert {:error, :approval, :effects_changed, _} = Plans.run(plan, @authority, fingerprint)
      assert Repo.reload!(course).registration_state == "open"

      {:ok, %{fingerprint: fingerprint}} = Plans.preview(plan, @authority)
      assert {:ok, _} = Plans.run(plan, @authority, fingerprint)
      assert Repo.reload!(late).registration_status == "rejected"
    end

    test "lifecycle actions find soft-deleted records" do
      student = insert(:student, deleted_at: DateTime.utc_now(:second))
      plan = Plan.new([%{op: :action, resource: "students", id: student.id, action: "restore"}])

      {:ok, %{fingerprint: fingerprint}} = Plans.preview(plan, @authority)
      assert {:ok, _} = Plans.run(plan, @authority, fingerprint)
      assert Repo.reload!(student).deleted_at == nil
    end

    test "a failing step rolls back the whole plan" do
      course = insert(:course)

      plan =
        Plan.new([
          %{op: :update, resource: "courses", id: course.id, attrs: %{title: "Science"}},
          %{op: :create, resource: "courses", attrs: %{}}
        ])

      assert {:error, :step_2, {:invalid, _}, %{step_1: _}} = Plans.run(plan, @authority, "any")
      assert {:error, :step_2, {:invalid, _}, %{step_1: _}} = Plans.preview(plan, @authority)
      assert Repo.reload!(course).title == course.title
    end

    test "a failing two-phase action names its own step" do
      course = insert(:course)
      student = insert(:student, school_id: course.school_id)
      params = %{score: nil, student_id: student.id}
      op = %{op: :action, resource: "courses", id: course.id, action: "submit-grade", params: params}

      assert {:error, :step_1, {:failed_step, :grade, {:invalid, _}}, _} = Plans.preview(Plan.new([op]), @authority)
    end

    test "runs under the reviewer's authority" do
      course = insert(:course)
      plan = Plan.new([%{op: :update, resource: "courses", id: course.id, attrs: %{title: "Science"}}])
      reviewer = Authority.new(:teacher, 1, scopes: %{school_id: course.school_id, teacher_id: course.teacher_id})

      assert {:error, :step_1, {:not_authorized, _}, _} = Plans.preview(plan, reviewer)
      {:ok, %{fingerprint: fingerprint}} = Plans.preview(plan, @authority)
      assert {:error, :step_1, {:not_authorized, _}, _} = Plans.run(plan, reviewer, fingerprint)
    end
  end

  describe "repo resolution" do
    # A plan batch runs in one Ecto transaction, which can only coordinate a
    # single repo: a transaction on repo A does not roll back a write through
    # repo B. resolve_repo must reject a batch whose ops span more than one
    # repo rather than silently running a cross-repo batch that cannot roll
    # back.
    #
    # The mock facades are created with Module.create/3 (:temporary), so they
    # are not persisted as .beam files and the beam-based Plans.Registry /
    # mix hawk.validate discovery never sees them — keeping this test
    # self-contained.
    defp temporary_facade(reader) do
      name = Module.concat(__MODULE__, "Facade#{:erlang.unique_integer([:positive])}")

      contents =
        quote do
          @moduledoc false
          def __hawk_resource__(:reader), do: unquote(reader)
          def __hawk_resource__(_), do: nil
        end

      Module.create(name, contents, Macro.Env.location(__ENV__))
      name
    end

    defmodule RepoA do
      @moduledoc false
      def repo, do: :repo_a
    end

    defmodule RepoB do
      @moduledoc false
      def repo, do: :repo_b
    end

    test "raises when a multi spans more than one repo" do
      multi =
        Hawk.Multi.new()
        |> Hawk.Multi.create(:step_1, temporary_facade(RepoA), %{}, @authority)
        |> Hawk.Multi.create(:step_2, temporary_facade(RepoB), %{}, @authority)

      assert_raise ArgumentError, ~r/share one repo/, fn ->
        Plans.resolve_repo(multi)
      end
    end

    test "returns the single repo when all ops share it" do
      multi =
        Hawk.Multi.new()
        |> Hawk.Multi.create(:step_1, temporary_facade(RepoA), %{}, @authority)
        |> Hawk.Multi.create(:step_2, temporary_facade(RepoA), %{}, @authority)

      assert Plans.resolve_repo(multi) == :repo_a
    end

    test "returns nil for an empty multi" do
      assert Plans.resolve_repo(Hawk.Multi.new()) == nil
    end
  end
end
