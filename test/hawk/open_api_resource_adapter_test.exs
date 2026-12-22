defmodule Hawk.OpenApiResourceAdapterTest do
  use ExUnit.Case, async: true

  test "OpenAPI accepts resource facades and documents adapter JSON:API contract" do
    spec = Hawk.OpenApi.spec([Videdal.ExternalCourses], title: "Test API")

    assert Map.has_key?(spec.paths, "/courses")
    refute Map.has_key?(spec.paths, "/internal_courses")

    course = Map.fetch!(spec.components.schemas, :ExternalCourseResource)

    assert course.description == "External course resource."
    assert course[:"x-resource-type"] == "courses"

    assert course.properties.attributes.properties == %{
             name: %{type: "string", description: "Public course name.", examples: ["Math"]},
             slug: %{type: "string", description: "Public course slug.", examples: ["math"]}
           }

    assert course.properties.relationships.properties.instructor == %{
             type: "object",
             description: "Public instructor relationship.",
             properties: %{
               data: %{
                 anyOf: [
                   %{
                     type: "object",
                     required: [:type, :id],
                     properties: %{
                       id: %{type: "string"},
                       type: %{type: "string", enum: ["teachers"]}
                     }
                   },
                   %{type: "null"}
                 ]
               },
               links: %{"$ref": "#/components/schemas/JsonApiLinks"}
             }
           }
  end

  test "write schemas use adapter names, source types, and capability metadata" do
    spec = Hawk.OpenApi.spec([Videdal.ExternalCourses], title: "Test API")

    create_schema =
      spec.paths["/courses"].post.requestBody.content["application/vnd.api+json"].schema

    update_schema =
      spec.paths["/courses/{id}"].patch.requestBody.content["application/vnd.api+json"].schema

    assert create_schema.properties.data.properties.attributes.properties == %{
             name: %{type: "string", description: "Public course name.", examples: ["Math"]},
             slug: %{type: "string", description: "Public course slug.", examples: ["math"]}
           }

    assert update_schema.properties.data.properties.attributes.properties == %{
             name: %{type: "string", description: "Public course name.", examples: ["Math"]}
           }

    assert create_schema.properties.data.properties.relationships.properties == %{
             instructor: %{
               type: "object",
               required: [:data],
               description: "Public instructor relationship.",
               properties: %{
                 data: %{
                   anyOf: [
                     %{
                       type: "object",
                       required: [:type, :id],
                       properties: %{
                         id: %{type: "string"},
                         type: %{type: "string", enum: ["teachers"]}
                       }
                     },
                     %{type: "null"}
                   ]
                 }
               }
             }
           }
  end

  test "include parsing resolves external relationship names at every path segment" do
    assert Hawk.JsonApi.Request.request_options(
             %{"include" => "instructor.campus"},
             reader: Videdal.ExternalCourses.Reader,
             model: Videdal.ExternalCourse
           ) == [preloads: [teacher: [:school]]]

    assert_raise Hawk.InputError, ~r/unknown include "teacher"/, fn ->
      Hawk.JsonApi.Request.request_options(
        %{"include" => "teacher"},
        reader: Videdal.ExternalCourses.Reader,
        model: Videdal.ExternalCourse
      )
    end
  end

  test "include and sort parameters expose adapter names where applicable" do
    spec = Hawk.OpenApi.spec([Videdal.ExternalCourses], title: "Test API") |> Hawk.Test.OpenApi.expand()
    parameters = spec.paths["/courses"].get.parameters

    assert %{
             name: "include",
             in: "query",
             schema: %{type: "string"}
           } = Enum.find(parameters, &(&1.name == "include"))

    assert %{
             name: "sort",
             in: "query",
             schema: %{
               type: "string",
               pattern: "^-?(?:public_slug)(?:,-?(?:public_slug))*$"
             },
             description:
               "Comma-separated sort fields. Prefix a field with `-` for descending order. " <>
                 "Allowed fields: public_slug."
           } in parameters
  end

  test "soft-delete lifecycle modes are documented as a filter" do
    spec = Hawk.OpenApi.spec([Videdal.Students], title: "Test API")
    parameter = Enum.find(spec.paths["/students"].get.parameters, &(Map.get(&1, :name) == "filter"))

    assert parameter.schema.properties.deleted == %{
             type: "string",
             enum: ["include", "only"]
           }

    assert parameter.description =~ "deleted"
  end

  test "OpenAPI omits resources with json_api disabled" do
    spec = Hawk.OpenApi.spec([Videdal.ExternalCourses, Videdal.InternalNotes], title: "Test API")

    assert Map.has_key?(spec.paths, "/courses")
    refute Map.has_key?(spec.paths, "/internal_notes")
    assert Map.has_key?(spec.components.schemas, :ExternalCourseResource)
    refute Map.has_key?(spec.components.schemas, :InternalNoteResource)
  end

  test "OpenAPI omits mutation operations for globally read-only resources" do
    spec = Hawk.OpenApi.spec([Videdal.CourseCatalog], title: "Test API")

    assert spec.paths["/course-catalog"].get
    refute Map.has_key?(spec.paths["/course-catalog"], :post)

    assert spec.paths["/course-catalog/{id}"].get
    refute Map.has_key?(spec.paths["/course-catalog/{id}"], :patch)
    refute Map.has_key?(spec.paths["/course-catalog/{id}"], :delete)
    refute Map.has_key?(spec.paths, "/course-catalog/{id}/-actions/{action}")

    assert Map.has_key?(spec.paths, "/course-catalog/{id}/relationships/{relationship}")
    assert Map.has_key?(spec.paths, "/course-catalog/{id}/{relationship}")
  end

  test "OpenAPI preserves mutations for resources with role-scoped writes" do
    spec = Hawk.OpenApi.spec([Videdal.Courses], title: "Test API")

    assert Map.has_key?(spec.paths["/courses"], :post)
    assert Map.has_key?(spec.paths["/courses/{id}"], :patch)
    assert Map.has_key?(spec.paths["/courses/{id}"], :delete)
    assert Map.has_key?(spec.paths["/courses/{id}/-actions/open-registration"], :post)
  end

  test "show id parameter documents short ids; mutations/actions/relationships require full UUIDs" do
    spec = Hawk.OpenApi.spec([Videdal.Courses], title: "Test API") |> Hawk.Test.OpenApi.expand()

    show_param = hd(spec.paths["/courses/{id}"].get.parameters)
    assert show_param.name == "id"
    assert show_param.schema.type == "string"
    assert is_binary(show_param.schema.pattern)
    assert show_param[:description] =~ "short id"
    refute Map.has_key?(show_param.schema, :format)

    for {method, path} <- [
          {:patch, "/courses/{id}"},
          {:delete, "/courses/{id}"},
          {:post, "/courses/{id}/-actions/open-registration"},
          {:post, "/courses/{id}/-actions/close-registration"},
          {:get, "/courses/{id}/relationships/{relationship}"},
          {:get, "/courses/{id}/{relationship}"}
        ] do
      id_param = hd(spec.paths[path][method].parameters)
      assert id_param.name == "id"

      assert id_param.schema == %{type: "string", format: "uuid"},
             "expected #{method} #{path} id parameter to require a full UUID"

      assert id_param.description =~ "Full UUID required"
    end
  end

  test "spec/2 requires :title" do
    assert_raise ArgumentError, ~r/requires :title/, fn ->
      Hawk.OpenApi.spec([Videdal.ExternalCourses])
    end
  end

  test "merges application-owned extra paths into the generated spec" do
    extra_paths = %{"/imports" => %{post: %{summary: "Import resources"}}}

    spec =
      Hawk.OpenApi.spec([Videdal.ExternalCourses],
        title: "Test API",
        extra_paths: extra_paths
      )

    assert spec.paths["/imports"] == extra_paths["/imports"]
  end
end
