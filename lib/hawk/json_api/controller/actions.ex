defmodule Hawk.JsonApi.Controller.Actions do
  @moduledoc false

  # Adapts custom and lifecycle actions to HTTP. Domain execution stays in
  # Hawk.Actions and application handlers; this module owns dry-run responses.
  import Hawk.JsonApi.ControllerSupport,
    only: [with_error_boundary: 2, authority!: 2, request_context: 1, json: 3, not_found: 1, respond: 5]

  alias Hawk.JsonApi.{ControllerSupport, Request}

  def action(conn, resource, _model, %{"id" => id, "action" => action_name} = params, public?) do
    do_action(conn, resource, id, action_name, params, public?)
  end

  defp do_action(conn, resource, id, action_name, params, public?) do
    with_error_boundary(conn, fn ->
      Request.validate_action_document!(params)
      authority = authority!(conn, public?)
      context = request_context(conn)
      identity = Hawk.JsonApi.Schema.identity_for_facade(resource)
      deleted = if Hawk.Actions.lifecycle_action?(resource, action_name), do: :only, else: :exclude

      case resource.one(
             authority: authority,
             context: context,
             filter: %{identity => Request.validate_uuid!(id)},
             deleted: deleted
           ) do
        {:ok, existing} ->
          respond_action(conn, resource, action_name, existing, params, authority)

        :not_found ->
          json(conn, 404, not_found(resource))
      end
    end)
  end

  defp respond_action(conn, resource, action_name, existing, params, authority) do
    if dry_run?(params) do
      respond_action_dry_run(conn, resource, action_name, existing, Map.get(params, "meta", %{}), authority)
    else
      dispatch_action(conn, resource, action_name, existing, Map.get(params, "meta", %{}), authority)
    end
  end

  defp dispatch_action(conn, resource, action_name, existing, meta, authority) do
    case Hawk.Actions.dispatch(resource, action_name, existing, meta, authority) do
      :unknown_action ->
        json(conn, 404, action_not_found(resource, action_name))

      {:ok, results} when is_map(results) and not is_struct(results) ->
        # A two-phase Action returns a map of step name to model. Render the
        # primary resource (the one the action is anchored to) as the JSON:API
        # document; secondary effects are not inlined here.
        primary = primary_result(results, resource.__hawk_resource__(:model))
        respond({:ok, primary}, conn, resource, model_module(existing), 200)

      {:error, step, reason, _prior_results} ->
        respond_failed_step(conn, resource, existing, step, reason)

      result ->
        respond(result, conn, resource, model_module(existing), 200)
    end
  end

  # A two-phase action reports which step failed. Validation errors use the same
  # step pointers as a dry-run, because the step may write another resource.
  defp respond_failed_step(conn, _resource, _existing, step, {:invalid, context}),
    do: json(conn, 422, %{errors: step_errors({step, context.changeset})})

  defp respond_failed_step(conn, resource, existing, _step, {:not_authorized, _context} = result),
    do: respond(result, conn, resource, model_module(existing), 200)

  defp respond_failed_step(conn, resource, existing, _step, {:error, message} = result) when is_binary(message),
    do: respond(result, conn, resource, model_module(existing), 200)

  # Other reasons come from application steps and may hold internal terms.
  defp respond_failed_step(conn, resource, existing, step, _reason),
    do: respond({:error, "action step #{step} failed"}, conn, resource, model_module(existing), 200)

  defp primary_result(results, primary_model) do
    Enum.find_value(results, fn {_name, value} ->
      if is_struct(value, primary_model), do: value
    end)
  end

  defp model_module(%module{}), do: module

  defp dry_run?(params) do
    case Map.get(params, "dry-run") do
      nil -> false
      value when value in [true, "true", "1", 1] -> true
      _ -> false
    end
  end

  defp respond_action_dry_run(conn, resource, action_name, existing, meta, authority) do
    actions_module = Hawk.Actions.actions_module(resource)

    with module when is_atom(module) and module != false <- actions_module,
         {:ok, actions} <- fetch_actions(module),
         {:ok, metadata} <- Map.fetch(actions, action_name) do
      change_fn = change_handler_fn(metadata)

      cond do
        function_exported?(module, change_fn, 3) ->
          changesets =
            apply(module, change_fn, [
              existing,
              Hawk.Actions.atomize_params(meta, metadata),
              authority
            ])

          render_dry_run(conn, resource, changesets)

        metadata.build == nil ->
          json(
            conn,
            400,
            ControllerSupport.bad_request(
              ControllerSupport.presentation(conn, resource),
              "action #{inspect(action_name)} is run-only and does not support dry-run"
            )
          )

        true ->
          json(conn, 404, action_not_found(resource, action_name))
      end
    else
      _ -> json(conn, 404, action_not_found(resource, action_name))
    end
  end

  defp change_handler_fn(%{change_handler: handler}), do: String.to_atom("#{handler}_change")
  defp change_handler_fn(%{handler: handler}), do: String.to_atom("#{handler}_change")

  defp fetch_actions(actions_module) do
    if function_exported?(actions_module, :__hawk_actions__, 0) do
      {:ok, actions_module.__hawk_actions__()}
    else
      :error
    end
  end

  defp render_dry_run(conn, resource, changesets) do
    # Commit stops at the first denied step; a dry-run can report all of them.
    denials = Enum.flat_map(changesets, fn {_step, changeset} -> authorization_errors(changeset) end)
    errors = Enum.flat_map(changesets, &step_errors/1)

    cond do
      denials != [] ->
        presentation = ControllerSupport.presentation(conn, resource)
        json(conn, 403, %{errors: Enum.flat_map(denials, &Hawk.Errors.to_json_api(presentation, &1).errors)})

      errors == [] ->
        json(conn, 200, %{data: nil, meta: %{"dry-run": true}})

      true ->
        json(conn, 422, %{errors: errors})
    end
  end

  defp authorization_errors(changeset) do
    for {_field, {message, opts}} <- changeset.errors, opts[:validation] == :authorization do
      Hawk.Error.not_authorized(message)
    end
  end

  defp step_errors({step, changeset}) do
    changeset
    |> Ecto.Changeset.traverse_errors(&error_detail/1)
    |> Enum.flat_map(fn {field, messages} ->
      Enum.map(
        messages,
        &%{
          status: "422",
          code: "invalid",
          title: "Validation error",
          detail: &1,
          source: %{pointer: "/data/#{step}/#{field}"}
        }
      )
    end)
  end

  defp error_detail({message, opts}) do
    # Interpolate only what the message uses: other opts may hold terms, such as
    # composite Ecto types, that cannot be converted to a string.
    Enum.reduce(opts, message, fn {key, value}, acc ->
      placeholder = "%{#{key}}"
      if String.contains?(acc, placeholder), do: String.replace(acc, placeholder, to_string(value)), else: acc
    end)
  end

  defp action_not_found(resource, action_name) do
    name =
      resource |> Module.split() |> List.last() |> Macro.underscore() |> String.trim_trailing("s")

    %{
      errors: [
        %{
          status: "404",
          code: "action_not_found",
          title: "Not found",
          detail: "#{action_name} is not a supported action for #{name}"
        }
      ]
    }
  end
end
