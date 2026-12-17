defmodule Hawk.MutationContext do
  @moduledoc """
  Write-side state object shared by writer helpers and repository boundaries.

  A mutation context carries one model, incoming attributes, authority,
  validation state, policy-validation state, and metadata through a guarded
  writer pipeline.
  """

  alias Ecto.Changeset
  alias Hawk.Authority
  alias Hawk.Error

  @type error :: :none | :invalid | :not_authorized

  @type t :: %__MODULE__{
          model: struct(),
          attrs: map(),
          authority: Authority.t(),
          changeset: Changeset.t(),
          operation: :create | :update | :delete | :restore | :hard_delete,
          error: error(),
          policy_validated?: boolean(),
          meta: map()
        }

  @enforce_keys [:model, :attrs, :authority, :changeset]
  defstruct [
    :model,
    :attrs,
    :authority,
    :changeset,
    :operation,
    error: :none,
    policy_validated?: false,
    meta: %{}
  ]

  @doc """
  Builds a fresh create context.
  """
  @spec create(struct(), map(), Authority.t()) :: t()
  def create(model, attrs, %Authority{} = authority) when is_struct(model) and is_map(attrs) do
    build(model, attrs, authority, :create)
  end

  @doc """
  Builds a fresh update context.
  """
  @spec update(struct(), map(), Authority.t()) :: t()
  def update(model, attrs, %Authority{} = authority) when is_struct(model) and is_map(attrs) do
    build(model, attrs, authority, :update)
  end

  @doc """
  Builds a fresh delete context.
  """
  @spec delete(struct(), Authority.t(), map()) :: t()
  def delete(model, %Authority{} = authority, attrs \\ %{})
      when is_struct(model) and is_map(attrs) do
    build(model, attrs, authority, :delete)
  end

  @doc false
  def restore(model, %Authority{} = authority, attrs \\ %{})
      when is_struct(model) and is_map(attrs) do
    build(model, attrs, authority, :restore)
  end

  @doc false
  def hard_delete(model, %Authority{} = authority)
      when is_struct(model) do
    build(model, %{}, authority, :hard_delete)
  end

  @doc """
  Adds a field validation error and marks the context invalid.
  """
  @spec add_error(t(), atom(), String.t(), keyword()) :: t()
  def add_error(%__MODULE__{} = context, field, message, opts \\ []) when is_atom(field) do
    %{
      context
      | changeset: Changeset.add_error(context.changeset, field, message, opts),
        error: :invalid
    }
  end

  @doc """
  Adds a validation error for a custom action parameter and marks the context
  invalid.

  JSON:API renders it with `source.pointer` `/meta/<param>`, the place the
  client sent the value, rather than `/data/attributes/<field>`. LiveView
  error maps key it by `param`, like `add_error/4`.
  """
  @spec add_param_error(t(), atom(), String.t(), keyword()) :: t()
  def add_param_error(%__MODULE__{} = context, param, message, opts \\ []) when is_atom(param) do
    add_error(context, param, message, Keyword.put(opts, :hawk_pointer, "/meta/#{param}"))
  end

  @doc """
  Runs a function only while the context has no error.
  """
  @spec guard(t(), (t() -> t())) :: t()
  def guard(%__MODULE__{error: :none} = context, fun) when is_function(fun, 1) do
    fun.(context)
  end

  def guard(%__MODULE__{} = context, fun) when is_function(fun, 1), do: context

  @doc """
  Stores pipeline metadata.
  """
  @spec put_meta(t(), atom(), term()) :: t()
  def put_meta(%__MODULE__{meta: meta} = context, key, value) when is_atom(key) do
    %{context | meta: Map.put(meta, key, value)}
  end

  @doc """
  Evaluates write policy if the context is still valid.
  """
  @spec validate_policy(t(), (t() -> boolean())) :: t()
  def validate_policy(%__MODULE__{} = context, predicate) when is_function(predicate, 1) do
    guard(context, fn context ->
      case predicate.(context) do
        true ->
          mark_policy_validated(context)

        :ok ->
          mark_policy_validated(context)

        false ->
          context
          |> put_authorization_error(default_authorization_error(context))
          |> mark_policy_validated()
          |> put_error(:not_authorized)

        {:error, error} when is_map(error) ->
          context
          |> put_authorization_error(error)
          |> mark_policy_validated()
          |> put_error(:not_authorized)
      end
    end)
  end

  @doc """
  Marks the context as having completed write-policy validation.
  """
  @spec mark_policy_validated(t()) :: t()
  def mark_policy_validated(%__MODULE__{} = context) do
    %{context | policy_validated?: true}
  end

  @doc """
  Sets the high-level context error.
  """
  @spec put_error(t(), error()) :: t()
  def put_error(%__MODULE__{} = context, error)
      when error in [:none, :invalid, :not_authorized] do
    %{context | error: error}
  end

  defp put_authorization_error(%__MODULE__{} = context, %Error{} = error) do
    put_meta(context, :authorization_error, error)
  end

  defp put_authorization_error(%__MODULE__{} = context, error) when is_map(error) do
    put_meta(context, :authorization_error, struct(Error, error))
  end

  defp default_authorization_error(%__MODULE__{} = context) do
    Error.not_authorized("You are not allowed to #{context.operation} this #{resource_name(context.model)}.")
  end

  defp resource_name(%module{}) do
    module
    |> Hawk.JsonApi.Schema.metadata()
    |> Map.fetch!(:type)
    |> singular_resource_type()
  end

  defp singular_resource_type(type) do
    type
    |> String.split("-")
    |> List.last()
    |> singularize()
  end

  defp singularize(type) do
    cond do
      String.ends_with?(type, "ies") -> String.replace_suffix(type, "ies", "y")
      String.ends_with?(type, "s") -> String.trim_trailing(type, "s")
      true -> type
    end
  end

  defp build(model, attrs, authority, operation) do
    %__MODULE__{
      model: model,
      attrs: attrs,
      authority: authority,
      changeset: Changeset.change(model),
      operation: operation
    }
  end
end
