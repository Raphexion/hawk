defmodule Hawk.Plans do
  @moduledoc """
  Executes and previews plans — batches of resource-shaped operations an AI
  authors and a human reviews before execution.

  Plans are a human-in-the-loop execution mode over the existing JSON:API/Action
  resource surface. Each plan op is a resource-shaped call (`:create`,
  `:update`, `:delete`, `:action`) that resolves to the resource facade and
  goes through the same `Policy` → `RepositoryBoundary` as a JSON:API
  controller. The whole batch runs in a single `Hawk.Multi` transaction,
  all-or-nothing, under the **reviewer's** authority. No AI in the loop at
  execution.

  ## Review and approval

  `preview/2` executes the plan, rolls back, and returns the results with a
  fingerprint of what the plan did. Store the fingerprint with the review, and
  pass it to `run/3` when the reviewer approves:

      {:ok, %{results: results, fingerprint: fingerprint}} = Hawk.Plans.preview(plan, reviewer)
      # ... the reviewer sees the results and approves ...
      {:ok, results} = Hawk.Plans.run(plan, reviewer, fingerprint)

  `run/3` compares fingerprints before it commits. If the plan, a record it
  names, or anything it writes has changed since the preview, it rolls back with
  `{:error, :approval, :effects_changed, results}`: preview again and ask for a
  new review.

  The fingerprint covers every write that goes through a Hawk writer or
  `Hawk.RepositoryBoundary`, including writes inside actions. It leaves out ids
  of new records and clock times, which differ on every run. Keep in mind:

    * An action's direct Repo calls and other side effects are not covered, and
      side effects such as email are not undone by a rollback.
    * A writer that puts a random value in its changeset never matches its
      preview. Generate such values with the schema's `:autogenerate`.
  """

  alias Hawk.Authority
  alias Hawk.JsonApi.Schema
  alias Hawk.Multi
  alias Hawk.Plan
  alias Hawk.Plans.{Fingerprint, Operation}
  alias Hawk.RepositoryBoundary

  @doc """
  Converts a plan into a `Hawk.Multi`: checks each op against
  `Hawk.Plans.Spec`, resolves its resource facade, and loads the record it names.

  Ops may have atom keys or the string keys of decoded JSON. Returns
  `{:ok, multi}` or `{:error, reason}`, where reason is one of:

    * `:empty_plan`
    * `{:invalid_op, step, message}` — the op is malformed or not in the spec
    * `{:unknown_resource, type}`
    * `{:not_found, type, id}` — missing, or not visible to the authority
  """
  @spec to_multi(Plan.t(), Authority.t()) :: {:ok, Multi.t()} | {:error, term()}
  def to_multi(%Plan{ops: []}, _authority), do: {:error, :empty_plan}

  def to_multi(%Plan{ops: ops}, authority) do
    with {:ok, operations} <- parse_ops(ops), do: build_multi(operations, authority)
  end

  # Check the whole plan before loading anything.
  defp parse_ops(ops) do
    ops
    |> Enum.with_index(1)
    |> reduce_ok([], fn {op, index}, parsed ->
      step = String.to_atom("step_#{index}")
      with {:ok, operation} <- Operation.parse(op, step), do: {:ok, [{step, operation} | parsed]}
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  defp build_multi(operations, authority) do
    reduce_ok(operations, Multi.new(), fn {name, operation}, multi ->
      with {:ok, model} <- load_member(operation, authority) do
        %{op: op, resource: resource, attrs: attrs, action: action, params: params} = operation
        {:ok, Multi.add_step(multi, step(name, op, resource, model, attrs, action, params, authority))}
      end
    end)
  end

  defp reduce_ok(items, acc, fun) do
    Enum.reduce_while(items, {:ok, acc}, fn item, {:ok, acc} ->
      case fun.(item, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp step(name, op, resource, model, attrs, action, params, authority) do
    %{
      name: name,
      op: op,
      resource: resource,
      model: model,
      attrs: attrs,
      action: action,
      params: params,
      authority: authority,
      fun: nil
    }
  end

  defp load_member(%{op: :create}, _authority), do: {:ok, nil}

  defp load_member(%{resource: resource, id: id, action: action}, authority) do
    identity = Schema.identity_for_facade(resource)
    # Restore and hard-delete act on records that are already soft-deleted.
    deleted = if Hawk.Actions.lifecycle_action?(resource, action), do: :only, else: :exclude

    case resource.one(authority: authority, filter: %{identity => id}, deleted: deleted) do
      {:ok, model} -> {:ok, model}
      :not_found -> {:error, {:not_found, Schema.metadata(resource.__hawk_resource__(:json_api)).type, id}}
    end
  end

  @doc """
  Executes an approved plan in a single transaction under the reviewer's
  authority. All-or-nothing: any step failure rolls back the whole batch.

  `fingerprint` is the one `preview/2` returned for the review. When the plan's
  effects no longer match it, nothing is committed and the result is
  `{:error, :approval, :effects_changed, results}`.

  The repo is resolved from the ops' resource readers; a plan batch runs in one
  transaction, so every op must share a single repo. `run/3` raises if the
  ops span more than one repo, since a transaction on one repo cannot roll
  back a write through another. Returns `{:ok, results_map}` or
  `{:error, failed_step_name, reason, prior_results}`. A plan that cannot start
  fails at `:setup` with a reason from `to_multi/2`.
  """
  @spec run(Plan.t(), Authority.t(), String.t()) ::
          {:ok, map()} | {:error, atom(), term(), map()}
  def run(%Plan{} = plan, %Authority{} = reviewer_authority, fingerprint) when is_binary(fingerprint),
    do: traced(:run, plan, reviewer_authority, fn -> do_run(plan, reviewer_authority, fingerprint) end)

  defp traced(operation, plan, authority, fun) do
    metadata = %{operation: operation, steps: length(plan.ops)}
    Hawk.Telemetry.span(:plan, authority, metadata, fun, &{%{}, Hawk.Telemetry.outcome(&1)})
  end

  defp do_run(plan, reviewer_authority, fingerprint) do
    with {:ok, multi} <- setup(plan, reviewer_authority) do
      approved = Multi.run(multi, :approval, fn _results -> check_approval(multi, fingerprint) end)

      {result, _writes} =
        RepositoryBoundary.capture_writes(fn -> Multi.execute(approved, resolve_repo(multi)) end)

      with {:ok, results} <- result, do: {:ok, Map.delete(results, :approval)}
    end
  end

  defp check_approval(multi, fingerprint) do
    if Fingerprint.build(multi.steps, RepositoryBoundary.captured_writes()) == fingerprint,
      do: {:ok, :approved},
      else: {:error, :effects_changed}
  end

  @doc """
  Previews a plan by executing it in a transaction and rolling back, with full
  fidelity including repo-level constraints.

  Returns `{:ok, %{results: results_map, fingerprint: fingerprint}}` or
  `{:error, failed_step_name, reason, prior_results}`. Pass the fingerprint to
  `run/3` to commit what was reviewed.
  """
  @spec preview(Plan.t(), Authority.t()) ::
          {:ok, %{results: map(), fingerprint: String.t()}} | {:error, atom(), term(), map()}
  def preview(%Plan{} = plan, %Authority{} = reviewer_authority),
    do: traced(:preview, plan, reviewer_authority, fn -> do_preview(plan, reviewer_authority) end)

  defp do_preview(plan, reviewer_authority) do
    with {:ok, multi} <- setup(plan, reviewer_authority) do
      {result, writes} =
        RepositoryBoundary.capture_writes(fn -> preview_execute(multi, resolve_repo(multi)) end)

      with {:ok, results} <- result,
           do: {:ok, %{results: results, fingerprint: Fingerprint.build(multi.steps, writes)}}
    end
  end

  defp setup(plan, authority) do
    with {:error, reason} <- to_multi(plan, authority), do: {:error, :setup, reason, %{}}
  end

  defp preview_execute(multi, repo) do
    if function_exported?(repo, :transaction, 1) and has_rollback?(repo) do
      preview_with_rollback(multi, repo)
    else
      # Test repo double: no real rollback needed, just execute and capture.
      Multi.execute(multi, repo)
    end
  end

  defp has_rollback?(repo) do
    Code.ensure_loaded?(repo) and function_exported?(repo, :rollback, 1)
  end

  defp preview_with_rollback(multi, repo) do
    {transaction_result, _discarded_capture} =
      RepositoryBoundary.capture_broadcasts(fn ->
        repo.transaction(fn -> preview_multi(multi, repo) end)
      end)

    case transaction_result do
      {:error, {:ok, results}} -> {:ok, results}
      {:error, {:error, name, reason, prior}} -> {:error, name, reason, prior}
    end
  end

  defp preview_multi(multi, repo) do
    case Multi.execute(multi, repo) do
      {:ok, results} -> repo.rollback({:ok, results})
      {:error, name, reason, prior} -> repo.rollback({:error, name, reason, prior})
    end
  end

  # A plan batch runs in a single Ecto transaction, which can only coordinate
  # one repo: a transaction on repo A does not roll back a write through repo
  # B. So an atomic plan batch requires every op to share a single repo. We
  # resolve each op's repo from its resource facade reader and raise if they
  # diverge, rather than silently running a cross-repo batch that cannot
  # actually roll back. A reader that exposes no repo/0 is also rejected,
  # since a Hawk.Reader.Resource always provides one — a missing repo is a
  # contract violation, not a signal to bypass the guard.
  @doc false
  def resolve_repo(multi) do
    case repo_per_step(multi) do
      [] -> nil
      [repo | rest] -> enforce_single_repo!(rest, repo)
    end
  end

  defp repo_per_step(multi) do
    multi
    |> Multi.to_list()
    |> Enum.map(&resource_repo/1)
  end

  defp resource_repo(%{resource: resource}) do
    case resource.__hawk_resource__(:reader) do
      reader when is_atom(reader) and not is_nil(reader) ->
        if Code.ensure_loaded?(reader) and function_exported?(reader, :repo, 0) do
          reader.repo()
        else
          raise ArgumentError,
                "Hawk plan op on #{inspect(resource)} resolved reader #{inspect(reader)} " <>
                  "which does not expose repo/0; a Hawk.Reader.Resource always provides one"
        end

      other ->
        raise ArgumentError,
              "Hawk plan op on #{inspect(resource)} did not resolve a reader " <>
                "(got #{inspect(other)}); every plan op must back onto a Hawk resource with a reader"
    end
  end

  defp enforce_single_repo!(repos, repo) do
    Enum.each(repos, fn other ->
      unless other == repo do
        raise ArgumentError,
              "Hawk plan batches run in a single transaction and require all ops to " <>
                "share one repo; found #{inspect(repo)} and #{inspect(other)}. " <>
                "Split the plan by repo, or ensure every op's resource reader uses " <>
                "the same repo."
      end
    end)

    repo
  end
end
