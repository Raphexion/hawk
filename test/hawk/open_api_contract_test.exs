defmodule Hawk.OpenApiContractTest do
  use ExUnit.Case, async: true

  alias Hawk.JsonApi.Request
  alias Hawk.Test.OpenApiNullablePresentation

  test "empty specifications retain reusable document schemas without resource references" do
    spec = Hawk.OpenApi.spec([], title: "Test API")

    assert spec.paths == %{}

    assert Enum.sort(Map.keys(spec.components.schemas)) ==
             [:JsonApiError, :JsonApiErrorDocument, :JsonApiIncludedResource, :JsonApiLinks, :JsonApiMeta]

    included = spec.components.schemas[:JsonApiIncludedResource]
    assert included.required == [:type, :id]
    refute Map.has_key?(included, :anyOf)

    assert spec.components.schemas[:JsonApiErrorDocument].properties.errors.items == %{
             "$ref": "#/components/schemas/JsonApiError"
           }
  end

  test "collection, member, mutation, and action responses share the resource document contract" do
    spec = Hawk.OpenApi.spec([Videdal.Courses], title: "Test API")
    resource_ref = %{"$ref": "#/components/schemas/CourseResource"}
    collection = spec.paths["/courses"].get.responses["200"].content["application/vnd.api+json"].schema
    assert collection.properties.data == %{type: "array", items: resource_ref}

    for {operation, status} <- [
          {spec.paths["/courses/{id}"].get, "200"},
          {spec.paths["/courses"].post, "201"},
          {spec.paths["/courses/{id}"].patch, "200"},
          {spec.paths["/courses/{id}/-actions/submit-grade"].post, "200"}
        ] do
      document = operation.responses[status].content["application/vnd.api+json"].schema
      assert document.required == [:data]
      assert document.properties.data == resource_ref
      assert Map.delete(document.properties, :data) == Map.delete(collection.properties, :data)
    end

    assert spec.paths["/courses/{id}"].delete.responses["204"] == %{description: "No content"}
  end

  test "relationship enums and unions are ordered by relationship name" do
    spec = Hawk.OpenApi.spec([Videdal.Courses], title: "Test API")

    for path <- ["/courses/{id}/relationships/{relationship}", "/courses/{id}/{relationship}"] do
      operation = spec.paths[path].get
      [relationship] = Enum.filter(operation.parameters, &(&1[:name] == "relationship"))
      names = relationship.schema.enum
      assert names == Enum.sort(names)

      union = operation.responses["200"].content["application/vnd.api+json"].schema.properties.data.anyOf

      types =
        union
        |> Enum.map(fn
          %{type: "array", items: items} -> items.properties.type.enum
          %{type: "object"} = object -> object.properties.type.enum
          %{type: "null"} -> nil
        end)
        |> Enum.reject(&is_nil/1)
        |> List.flatten()

      assert types == ["enrollments", "grades", "schools", "teachers"]
    end
  end

  test "nullable declarations retain UTC formats and ordinary fields remain non-null" do
    spec =
      Hawk.OpenApi.spec([Videdal.Students], title: "Test API", presentation: OpenApiNullablePresentation)

    attrs = spec.components.schemas[:StudentResource].properties.attributes.properties

    assert attrs.deleted_at == %{type: ["string", "null"], format: "date-time", description: "Deletion timestamp."}
    assert attrs.archived_at == %{type: "string", format: "date-time", description: "Archive timestamp."}
    assert OpenApiNullablePresentation.__hawk_json_api__().attributes.deleted_at.nullable
  end

  test "dates carry the date format" do
    spec = Hawk.OpenApi.spec([Videdal.Enrollments], title: "Test API")
    assert spec.components.schemas[:EnrollmentResource].properties.attributes.properties.enrolled_on.format == "date"
  end

  test "all generated secured operations describe authentication errors including deletes and actions" do
    spec =
      Hawk.OpenApi.spec([Videdal.Courses], title: "Test API", security: [%{"bearerAuth" => []}])
      |> Hawk.Test.OpenApi.expand()

    for {_path, operations} <- spec.paths, {_method, operation} <- operations do
      assert operation.responses["401"].content["application/vnd.api+json"].schema == %{
               "$ref": "#/components/schemas/JsonApiErrorDocument"
             }
    end
  end

  test "public specs do not assume an authentication pipeline" do
    spec = Hawk.OpenApi.spec([Videdal.Courses], title: "Test API")
    refute Map.has_key?(spec.paths["/courses"].get.responses, "401")
  end

  test "combined includes and recursive paths are not constrained by a finite enum" do
    spec = Hawk.OpenApi.spec([Videdal.ExternalCourses], title: "Test API") |> Hawk.Test.OpenApi.expand()

    for path <- ["/courses", "/courses/{id}"] do
      include = Enum.find(spec.paths[path].get.parameters, &(&1.name == "include"))
      assert include.schema == %{type: "string"}
    end

    assert Request.request_options(
             %{"include" => "instructor,instructor.campus"},
             reader: Videdal.ExternalCourses.Reader,
             model: Videdal.ExternalCourse
           ) == [preloads: [teacher: [:school]]]
  end
end
