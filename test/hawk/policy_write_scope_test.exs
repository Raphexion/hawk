defmodule Hawk.PolicyWriteScopeTest do
  # Counts queries through global telemetry, so other tests must not run alongside.
  use Videdal.DatabaseCase, async: false

  alias Hawk.{Authority, MutationContext, Writer}
  alias Videdal.{Course, Grade}

  defmodule Grades.Policy do
    use Hawk.Policy, reader: Videdal.Grades.Reader

    read do
      role(:teacher, scopes: [:school_id, :teacher_id])
      role(:school_admin, scopes: [:school_id])
    end

    # `:teacher_id` is a custom reader filter that joins through the course.
    write restore_roles: [:school_admin], hard_delete_roles: [:principal] do
      role(:principal, :all)
      role(:school_admin, scopes: [:school_id])
      role(:teacher, scopes: [:school_id, :teacher_id])
    end
  end

  setup do
    school = insert(:school)
    teacher = insert(:teacher, school_id: school.id)
    course = insert(:course, school_id: school.id, teacher_id: teacher.id)
    colleague = insert(:teacher, school_id: school.id)
    colleague_course = insert(:course, school_id: school.id, teacher_id: colleague.id)
    student = insert(:student, school_id: school.id)

    %{
      school: school,
      course: course,
      colleague_course: colleague_course,
      student: student,
      teacher: Authority.new(:teacher, teacher.id, scopes: %{school_id: school.id, teacher_id: teacher.id}),
      admin: Authority.new(:school_admin, 1, scopes: %{school_id: school.id})
    }
  end

  defp creating(attrs, authority) do
    %Grade{} |> MutationContext.create(attrs, authority) |> Writer.cast([:score, :school_id, :student_id, :course_id])
  end

  defp updating(grade, attrs, authority) do
    grade |> MutationContext.update(attrs, authority) |> Writer.cast([:score, :school_id, :student_id, :course_id])
  end

  defp grade(context, course) do
    insert(:grade, school_id: context.school.id, student_id: context.student.id, course_id: course.id)
  end

  test "create checks the new row, including filters that join other tables", context do
    attrs = %{score: 7, school_id: context.school.id, student_id: context.student.id, course_id: context.course.id}

    assert Grades.Policy.create?(creating(attrs, context.teacher))
    refute Grades.Policy.create?(creating(%{attrs | course_id: context.colleague_course.id}, context.teacher))
    refute Grades.Policy.create?(creating(%{attrs | school_id: insert(:school).id}, context.teacher))
    refute Grades.Policy.create?(creating(%{attrs | course_id: nil}, context.teacher))
  end

  test "update checks both the stored and the resulting row", context do
    own = grade(context, context.course)
    colleagues = grade(context, context.colleague_course)

    assert Grades.Policy.update?(updating(own, %{score: 1}, context.teacher))
    refute Grades.Policy.update?(updating(colleagues, %{score: 1}, context.teacher))
    # Taking a row over, and moving one out of scope.
    refute Grades.Policy.update?(updating(colleagues, %{course_id: context.course.id}, context.teacher))
    refute Grades.Policy.update?(updating(own, %{course_id: context.colleague_course.id}, context.teacher))
    # Another role's wider scope allows the same move.
    assert Grades.Policy.update?(updating(own, %{course_id: context.colleague_course.id}, context.admin))
  end

  test "the stored row decides, not the struct the caller holds", context do
    colleagues = grade(context, context.colleague_course)
    doctored = %{colleagues | course_id: context.course.id}

    refute Grades.Policy.update?(updating(doctored, %{score: 1}, context.teacher))
    refute Grades.Policy.delete?(MutationContext.delete(doctored, context.teacher))
    refute Grades.Policy.delete?(MutationContext.delete(%Grade{}, context.teacher))
  end

  test "restore and hard delete can be narrowed and keep the role's scope", context do
    own = grade(context, context.course)
    foreign = insert(:grade)

    assert Grades.Policy.delete?(MutationContext.delete(own, context.teacher))
    refute Grades.Policy.restore?(MutationContext.restore(own, context.teacher))
    assert Grades.Policy.restore?(MutationContext.restore(own, context.admin))
    refute Grades.Policy.restore?(MutationContext.restore(foreign, context.admin))
    refute Grades.Policy.hard_delete?(MutationContext.hard_delete(own, context.admin))
  end

  test "roles, missing scopes and readonly authorities fail closed", context do
    own = grade(context, context.course)
    allowed? = fn authority -> Grades.Policy.update?(updating(own, %{score: 1}, authority)) end

    assert allowed?.(Authority.system())
    assert allowed?.(Authority.new(:principal, 1))
    refute allowed?.(Authority.new(:student, 1))
    refute allowed?.(Authority.new(:teacher, 1, scopes: %{school_id: context.school.id}))
    refute allowed?.(Authority.readonly(context.teacher))
    refute allowed?.(Authority.public())
  end

  test "each scoped check is one query and unrestricted roles run none", context do
    own = grade(context, context.course)
    change = fn authority -> fn -> Grades.Policy.update?(updating(own, %{score: 1}, authority)) end end

    assert {true, 1} = count_queries(change.(context.teacher))
    assert {true, 0} = count_queries(change.(Authority.new(:principal, 1)))
  end

  test "candidate rows carry every column type of a schema", context do
    policy_context =
      %Course{}
      |> MutationContext.create(
        %{title: "Math", seat_count: 3, school_id: context.school.id, teacher_id: context.teacher.identity},
        context.admin
      )
      |> Writer.cast([:title, :seat_count, :school_id, :teacher_id])

    filter = %{school_id: context.school.id, title: "Math"}
    assert Hawk.Policy.WriteScope.allowed?(policy_context, Videdal.Courses.Reader, filter)
    refute Hawk.Policy.WriteScope.allowed?(policy_context, Videdal.Courses.Reader, %{filter | title: "Art"})

    school = %{context.school | location: %Geo.Point{coordinates: {12.5, 55.6}, srid: 4326}}
    located = MutationContext.create(school, %{}, context.admin)
    assert Hawk.Policy.WriteScope.allowed?(located, Videdal.Schools.Reader, %{name: school.name})
  end

  test "a policy without a Hawk reader explains what is missing", context do
    assert_raise ArgumentError, ~r/pass `use Hawk.Policy, reader: MyReader`/, fn ->
      Hawk.Policy.WriteScope.allowed?(creating(%{}, context.teacher), Missing.Reader, %{school_id: 1})
    end
  end

  defmodule Exotic do
    use Ecto.Schema

    # No such table or prefix exists: a create must only touch the candidate row.
    @schema_prefix "nowhere"
    @primary_key {:id, :binary_id, autogenerate: true}
    schema "exotic" do
      field(:status, Ecto.Enum, values: [:draft, :live])
      field(:renamed, :string, source: :legacy_name)
      field(:tags, {:array, :string})
      field(:settings, :map)
      field(:entries, {:array, :map})
      field(:price, :decimal)
      field(:on, :date)
      field(:at, :utc_datetime)
      field(:virtual, :string, virtual: true)

      embeds_one :one, One do
        field(:name, :string)
      end

      embeds_many :many, Many do
        field(:name, :string)
      end

      timestamps()
    end
  end

  defmodule Exotic.Reader do
    use Hawk.Reader.Resource, repo: Videdal.Repo, schema: Exotic, policy: Grades.Policy

    filter(:status)
    filter(:renamed)
    filter(:price)

    filter :tagged do
      fn {:eq, tag} -> dynamic([root: row], ^tag in row.tags) end
    end
  end

  test "candidate rows support enums, embeds, arrays, renamed columns and prefixes", context do
    row = %{
      status: :live,
      renamed: "x",
      tags: ["a", "b"],
      settings: %{"k" => 1},
      entries: [%{"k" => 1}],
      price: Decimal.new("1.50"),
      on: ~D[2026-01-01],
      at: ~U[2026-01-01 00:00:00Z],
      one: %{name: "one"},
      many: [%{name: "many"}]
    }

    filter = %{status: :live, renamed: "x", price: Decimal.new("1.5"), tagged: "b"}

    for attrs <- [row, Map.take(row, [:status, :renamed, :tags, :price])] do
      created = MutationContext.create(%Exotic{}, attrs, context.admin)
      created = %{created | changeset: Ecto.Changeset.change(%Exotic{}, attrs)}

      assert Hawk.Policy.WriteScope.allowed?(created, Exotic.Reader, filter)
      refute Hawk.Policy.WriteScope.allowed?(created, Exotic.Reader, %{filter | status: :draft})
      refute Hawk.Policy.WriteScope.allowed?(created, Exotic.Reader, %{filter | tagged: "c"})
    end
  end

  defmodule UnscopedWrites.Policy do
    use Hawk.Policy

    read do
      role(:teacher, scopes: [:school_id])
      role(:admin, :all)
    end

    write(roles: [:teacher, :admin])
  end

  defmodule UnscopedWrites.Reader do
    def filter_keys, do: [:school_id]
  end

  defmodule DeliberateWrites.Policy do
    use Hawk.Policy

    read do
      role(:teacher, scopes: [:school_id])
    end

    write do
      role(:teacher, :all)
    end
  end

  defmodule DeliberateWrites.Reader do
    def filter_keys, do: [:school_id]
  end

  defmodule UnknownFilter.Policy do
    use Hawk.Policy

    read do
      role(:teacher, :all)
    end

    write do
      role(:teacher, scopes: [:owner_id])
    end
  end

  test "contract validation rejects unscoped writes for scoped readers unless deliberate" do
    validate = &Hawk.ResourceContract.validate!(&1, Grade, json_api: Videdal.Grades.JsonApi)

    assert_raise ArgumentError, ~r/lets roles with scoped reads write any row.*: :teacher$/s, fn ->
      validate.(UnscopedWrites)
    end

    assert :ok = validate.(DeliberateWrites)

    assert_raise ArgumentError, "policy write filters must be declared reader filters: :owner_id", fn ->
      validate.(UnknownFilter)
    end
  end
end
