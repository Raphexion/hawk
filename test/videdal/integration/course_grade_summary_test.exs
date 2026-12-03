defmodule Videdal.Integration.CourseGradeSummaryTest.Reader do
  @moduledoc false

  use Hawk.Reader.Resource,
    repo: Videdal.Repo,
    schema: Videdal.CourseGradeSummary,
    policy: Videdal.CourseGradeSummaries.Policy

  filter(:school_id)
  filter(:course_id)
end

defmodule Videdal.Integration.CourseGradeSummaryTest do
  use Videdal.DatabaseCase, async: false

  alias Hawk.Authority
  alias Videdal.{Course, Grade, Repo, School, Student, Teacher}
  alias Videdal.Integration.CourseGradeSummaryTest.Reader

  setup do
    {:ok, seed_school()}
  end

  test "course grade summaries are readable within the reader's own school only", data do
    student =
      Authority.new(:student, data.student.id, scopes: %{school_id: data.school.id, student_id: data.student.id})

    other_school_student = Authority.new(:student, data.student.id, scopes: %{school_id: Ecto.UUID.generate()})

    assert [%Videdal.CourseGradeSummary{grade_count: 2, average_score: 11.0}] =
             Reader.all(authority: student, filter: %{course_id: data.course.id})

    for authority <- [other_school_student, Authority.public(), Authority.new(:unknown, 1)] do
      assert [] = Reader.all(authority: authority, filter: %{course_id: data.course.id})
    end
  end

  defp seed_school do
    school = Repo.insert!(%School{name: "Videdal Skole"})
    teacher = Repo.insert!(%Teacher{name: "Ms. Curie", school_id: school.id})
    student = Repo.insert!(%Student{name: "Ada", school_id: school.id})
    other_student = Repo.insert!(%Student{name: "Grace", school_id: school.id})

    course =
      Repo.insert!(%Course{title: "Math", school_id: school.id, teacher_id: teacher.id})

    Repo.insert!(%Grade{
      score: 12,
      school_id: school.id,
      student_id: student.id,
      course_id: course.id
    })

    Repo.insert!(%Grade{
      score: 10,
      school_id: school.id,
      student_id: other_student.id,
      course_id: course.id
    })

    %{school: school, student: student, course: course}
  end
end
