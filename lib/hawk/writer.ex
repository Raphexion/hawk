defmodule Hawk.Writer do
  @moduledoc """
  Guarded writer helpers for mutation-context pipelines.

  These helpers are the runtime layer that future writer DSL declarations should
  compile into.
  """

  alias Ecto.Changeset
  alias Hawk.MutationContext
  alias Hawk.Writer.RelationshipAuthorization

  @type validator_error ::
          {:error, atom(), String.t()}
          | {:error, atom(), String.t(), keyword()}

  @doc """
  Extracts a changeset from a mutation context for non-persisting form validation.

  The default `:validate` action follows Phoenix LiveView conventions: invalid
  changesets render errors while the form is being edited, without crossing the
  repository boundary.

  A denied write also yields an invalid changeset: it carries a `:base` error
  tagged `validation: :authorization`, so validation never approves a write that
  the policy would reject on commit.
  """
  @spec changeset(MutationContext.t(), atom()) :: Changeset.t()
  def changeset(%MutationContext{changeset: %Changeset{}} = context, action \\ :validate)
      when is_atom(action) do
    %{put_authorization_error(context) | action: action}
  end

  defp put_authorization_error(%MutationContext{error: :not_authorized, changeset: %{valid?: true}} = context) do
    detail = Map.fetch!(context.meta, :authorization_error).detail
    Changeset.add_error(context.changeset, :base, detail, validation: :authorization)
  end

  defp put_authorization_error(%MutationContext{changeset: changeset}), do: changeset

  @doc """
  Adds default attrs with put-if-missing semantics.

  Zero-arity function defaults are evaluated only when the default is applied.
  One-argument function defaults receive the current mutation context.
  """
  @spec defaults(MutationContext.t(), map() | keyword()) :: MutationContext.t()
  def defaults(%MutationContext{} = context, defaults) do
    MutationContext.guard(context, fn context ->
      %{context | attrs: merge_defaults(context.attrs, Map.new(defaults), context)}
    end)
  end

  @doc """
  Casts permitted attrs into the context changeset.

  Ecto accepts any string for a `:binary_id` field and only fails when it runs
  the query. Hawk rejects malformed identifiers here, as validation errors.
  """
  @spec cast(MutationContext.t(), [atom()]) :: MutationContext.t()
  def cast(%MutationContext{} = context, permitted) when is_list(permitted) do
    MutationContext.guard(context, fn context ->
      context.changeset
      |> Changeset.cast(context.attrs, permitted)
      |> validate_identifiers(permitted)
      |> put_changeset(context)
    end)
  end

  defp validate_identifiers(changeset, permitted) do
    Enum.reduce(permitted, changeset, fn field, changeset ->
      with :binary_id <- Map.get(changeset.types, field),
           {:ok, value} when not is_nil(value) <- Changeset.fetch_change(changeset, field),
           :error <- Ecto.UUID.cast(value) do
        Changeset.add_error(changeset, field, "is invalid", type: :binary_id, validation: :cast)
      else
        _not_a_malformed_identifier -> changeset
      end
    end)
  end

  @doc """
  Validates required fields on the context changeset.
  """
  @spec validate_required(MutationContext.t(), [atom()]) :: MutationContext.t()
  def validate_required(%MutationContext{} = context, fields) when is_list(fields) do
    validate_required(context, fields, [])
  end

  @doc """
  Validates required fields on the context changeset with Ecto options.
  """
  @spec validate_required(MutationContext.t(), [atom()], keyword()) :: MutationContext.t()
  def validate_required(%MutationContext{} = context, fields, opts)
      when is_list(fields) and is_list(opts) do
    MutationContext.guard(context, fn context ->
      context.changeset
      |> Changeset.validate_required(fields, opts)
      |> put_changeset(context)
    end)
  end

  @doc """
  Runs an Ecto changeset validator against the context changeset.

  Use this for validations that need native `Ecto.Changeset` APIs such as
  `validate_number/3`, `validate_inclusion/4`, or `unique_constraint/3`.
  Use `validate/2` for pure domain validators that return Hawk validator errors.
  """
  @spec validate_changeset(MutationContext.t(), (Changeset.t() -> Changeset.t())) ::
          MutationContext.t()
  def validate_changeset(
        %MutationContext{error: :none, changeset: %Changeset{valid?: false}} = context,
        validator
      )
      when is_function(validator, 1) do
    MutationContext.put_error(context, :invalid)
  end

  def validate_changeset(%MutationContext{} = context, validator)
      when is_function(validator, 1) do
    MutationContext.guard(context, fn context ->
      context.changeset
      |> validator.()
      |> put_changeset(context)
    end)
  end

  @constraint_validators %{
    unique: :unique_constraint,
    foreign_key: :foreign_key_constraint,
    assoc: :assoc_constraint,
    check: :check_constraint,
    exclusion: :exclusion_constraint
  }

  @doc """
  Adds a database constraint to the context changeset.

  `kind` is one of `:unique`, `:foreign_key`, `:assoc`, `:check`, or
  `:exclusion`, desugaring to the matching `Ecto.Changeset` constraint
  validator. This is the runtime helper behind the writer DSL `constraint/2`
  step; it is rarely called directly.
  """
  @spec constraint(MutationContext.t(), atom(), atom(), keyword()) :: MutationContext.t()
  def constraint(%MutationContext{} = context, kind, field, opts \\ [])
      when is_atom(kind) and is_atom(field) and is_list(opts) do
    validator = Map.fetch!(@constraint_validators, kind)

    validate_changeset(context, fn changeset ->
      apply(Changeset, validator, [changeset, field, opts])
    end)
  end

  @doc """
  Authorizes effective belongs-to identifiers through their related readers.

  Names use the model's association reader metadata. `{name, reader}` entries
  override that reader. All non-nil references are checked in one SQL query;
  nil references are skipped, so required relationships need `validate_required`.
  Reader policies, lifecycle filters, and resource scopes are applied. This
  checks reference visibility, not permission to mutate the related resource.
  Existing errors skip the check. Callers should validate the write policy first.
  """
  @spec authorize_relationships(MutationContext.t(), [atom() | {atom(), module()}], module()) :: MutationContext.t()
  def authorize_relationships(%MutationContext{} = context, relationships, repo) do
    RelationshipAuthorization.authorize(context, relationships, repo)
  end

  @doc false
  # Runs the validators only for an authorized write. They may also set values,
  # and what they set must be authorized as well.
  def authorize_before(%MutationContext{} = context, authorize, validators)
      when is_function(authorize, 1) and is_function(validators, 1) do
    authorized = authorize.(context)
    validated = validators.(authorized)

    if validated.changeset.changes == authorized.changeset.changes,
      do: validated,
      else: authorize.(validated)
  end

  @doc """
  Normalizes changed string fields with the default string normalizer.
  """
  @spec normalize(MutationContext.t(), [atom()]) :: MutationContext.t()
  def normalize(%MutationContext{} = context, fields) do
    normalize(context, fields, &default_normalize/1)
  end

  @doc """
  Normalizes changed string fields with a custom unary function.
  """
  @spec normalize(MutationContext.t(), [atom()], (String.t() -> term())) :: MutationContext.t()
  def normalize(%MutationContext{} = context, fields, normalizer)
      when is_list(fields) and is_function(normalizer, 1) do
    MutationContext.guard(context, fn context ->
      changeset =
        Enum.reduce(fields, context.changeset, fn field, changeset ->
          normalize_change(changeset, field, normalizer)
        end)

      put_changeset(changeset, context)
    end)
  end

  @doc """
  Runs a custom validator against the mutation context.

  Supported return shapes:

    * `:ok`
    * `{:error, field, message}`
    * `{:error, field, message, opts}`
    * a list of either error tuple shape
  """
  @spec validate(MutationContext.t(), (MutationContext.t() ->
                                         :ok
                                         | validator_error()
                                         | [
                                             validator_error()
                                           ])) :: MutationContext.t()
  def validate(%MutationContext{} = context, validator) when is_function(validator, 1) do
    MutationContext.guard(context, fn context ->
      validator.(context)
      |> apply_validator_result(context)
    end)
  end

  defp merge_defaults(attrs, defaults, context) do
    Enum.reduce(defaults, attrs, fn {key, value}, acc ->
      put_default(acc, key, value, context)
    end)
  end

  defp put_default(attrs, key, value, context) do
    key = default_key(attrs, key)
    Map.put_new_lazy(attrs, key, fn -> resolve_default(value, context) end)
  end

  defp resolve_default(value, _context) when is_function(value, 0), do: value.()
  defp resolve_default(value, context) when is_function(value, 1), do: value.(context)
  defp resolve_default(value, _context), do: value

  defp default_key(attrs, key) when is_atom(key) do
    string_key = Atom.to_string(key)

    if Enum.any?(attrs, fn {existing_key, _value} -> is_binary(existing_key) end) do
      string_key
    else
      key
    end
  end

  defp default_key(_attrs, key), do: key

  defp normalize_change(changeset, field, normalizer) do
    case Changeset.fetch_change(changeset, field) do
      {:ok, value} when is_binary(value) ->
        Changeset.put_change(changeset, field, normalizer.(value))

      _other ->
        changeset
    end
  end

  defp default_normalize(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      normalized -> normalized
    end
  end

  defp apply_validator_result(:ok, context), do: context
  defp apply_validator_result([], context), do: context

  defp apply_validator_result([_head | _tail] = errors, context) do
    Enum.reduce(errors, context, &add_validator_error/2)
  end

  defp apply_validator_result(error, context) when is_tuple(error) do
    add_validator_error(error, context)
  end

  defp apply_validator_result(result, _context) do
    raise ArgumentError, "unsupported validator result: #{inspect(result)}"
  end

  defp add_validator_error({:error, field, message}, context)
       when is_atom(field) and is_binary(message) do
    MutationContext.add_error(context, field, message)
  end

  defp add_validator_error({:error, field, message, opts}, context)
       when is_atom(field) and is_binary(message) and is_list(opts) do
    MutationContext.add_error(context, field, message, opts)
  end

  defp add_validator_error(result, _context) do
    raise ArgumentError, "unsupported validator result: #{inspect(result)}"
  end

  defp put_changeset(%Changeset{} = changeset, %MutationContext{} = context) do
    context = %{context | changeset: changeset}

    if changeset.valid? do
      context
    else
      MutationContext.put_error(context, :invalid)
    end
  end
end
