defmodule Hawk.Policy do
  @moduledoc """
  The read/write authorization DSL for a Hawk resource.

  A policy answers two questions: *who can read which rows?* (the read policy)
  and *who can mutate?* (the write policy). The DSL generates the boring cases;
  resource readers own the query joins and custom filters needed to *compile*
  a read policy into an actual Ecto filter.

  Read and write are declared separately, because people can often read more
  than they may change. Both use the same roles, scopes and reader filters.

  ## Read policy

  `read/1` declares which roles can read, and how their access is narrowed:

      read do
        role(:system, :all)
        role(:public, :all)
        role(:school_admin, scopes: [:school_id])
        role(:teacher, scopes: [:school_id, :teacher_id])
      end

    * `role(:any, :all)` — the role sees every row. `:system` and `:public`
      are the reserved special roles; `:public` is the anonymous visitor
      (`Hawk.Authority.public/0`), readonly and granted nothing unless a policy
      names it.
    * `read(:all)` — shorthand for `role(role, :all)` for every role in the
      application's `config :hawk, :read_all, [...]` list. Hawk has no
      implicit "every role": the application decides what `:all` means.
    * `role(:role, scopes: [:col, ...])` — the role only sees rows where each
      named column equals the authority's scope of the same name. The reader
      must declare a matching `filter/1` for each scoped column, enforced by
      `Hawk.ResourceContract`.
    * `role(:role, scopes: [{:external_col, :scope_key}, ...])` — map a scope to
      a different filter column.
    * `role(:role, filter: %{col: value})` — a static literal filter merged into
      the scoped filter.

  The generated `read_filter/1` returns `:all`, `:none`, or a filter map the
  reader compiles into the query.

  ## Write policy

  `write/1` declares who can create/update/delete, and which rows:

      write do
        role(:principal, :all)
        role(:school_admin, scopes: [:school_id])
        role(:teacher, scopes: [:school_id, :teacher_id])
      end

  `role/2` takes the same options as in the read policy, and scopes name the same
  reader filters, including custom filters that join other tables. The row must
  be in scope both as it is stored and as the write would leave it: a caller can
  neither change a row outside their scope nor move a row in or out of it. A
  create checks only the new row.

  Hawk asks the database before writing, with one query, so form validation and
  dry-runs give the same answer as a commit. The new row is not in its table yet:
  a filter that looks the row up in its own table, or through its children,
  cannot match on create and denies it. The check does not lock related rows;
  keep database constraints for guarantees under concurrency.

  The filters come from the sibling `Reader`. Pass
  `use Hawk.Policy, reader: MyReader` when it lives elsewhere.

  When every listed role may write every row, use the flat form:

      write(roles: [:admin])

  `mix hawk.validate` rejects the flat form for a role whose reads are scoped.
  Write `role(:name, :all)` in a block if that is really intended.

  For simple ownership-based writes, require model/changeset fields to match
  authority scopes without a query:

      write(roles: [:teacher], owned_by: [teacher_id: :teacher_id])

  `owned_by` pairs a model/changeset field with an authority scope; all pairs
  must match for the write to proceed. Except on create, both the stored value
  and the resulting value must match, so a caller can neither take over
  another owner's record nor give their own away. `:system` always passes; `:readonly`
  always fails. `write(:never)` disables all mutation (use this for read-only
  resources that still keep a writer for form generation, or to hard-stop).

  Soft-delete writers also use `restore?/1` and `hard_delete?/1`. Their roles
  default to `:roles` and can be narrowed independently with `:restore_roles`
  and `:hard_delete_roles`, also before a block:
  `write restore_roles: [:admin] do ... end`. A role's scope applies to every
  operation it may perform.

  ## Generated functions

    * `read_filter/1` — compiles an `Hawk.Authority` into `:all`, `:none`, or a
      filter map.
    * `create?/1`, `update?/1`, `delete?/1`, `restore?/1`, and
      `hard_delete?/1` — take an `Hawk.MutationContext` and return a boolean.
    * `__hawk_policy__/0` — the read-role and write-role declarations and the
      write capability (`:never` or `:available`), used by route generation and
      contract validation.

  ## See also

    * `Hawk.Authority` — the actor the policy decides against.
    * `Hawk.Policy.Assertions` — compact read-policy matrix tests.
    * `Hawk.MutationContext` — carries the changeset + authority for write checks.
  """

  defmacro __using__(opts) do
    default_reader = __CALLER__.module |> Module.split() |> Enum.drop(-1) |> Kernel.++(["Reader"]) |> Module.concat()
    reader = opts |> Keyword.get(:reader, default_reader) |> Hawk.RuntimeAlias.expand(__CALLER__)

    quote do
      import Hawk.Policy, only: [read: 1, role: 2, write: 1, write: 2]

      @hawk_policy_reader unquote(reader)
      @hawk_policy_role_kind :hawk_policy_read_roles
      Module.register_attribute(__MODULE__, :hawk_policy_read_roles, accumulate: true)
      Module.register_attribute(__MODULE__, :hawk_policy_write_roles, accumulate: true)
      Module.register_attribute(__MODULE__, :hawk_policy_write_declaration, persist: false)
      @before_compile Hawk.Policy
    end
  end

  @doc """
  Declares the read policy: which roles can read, and how their access narrows.

  With `:all`, every role in the application's `:all` role list can read every
  row. The application defines that list once, at compile time:

      config :hawk, :read_all, [:system, :admin, :teacher, :student]

  Visitors (`Hawk.Authority.public/0`) are included only when the list names
  `:public`. With a `do` block, enumerate `role/2` entries. See the module docs
  for the scoping forms.
  """
  defmacro read(:all) do
    quote do
      for role <- Hawk.Policy.__read_all__!(Application.compile_env(:hawk, :read_all)) do
        @hawk_policy_read_roles {role, :all}
      end
    end
  end

  defmacro read(do: block) do
    quote do
      unquote(block)
    end
  end

  @doc """
  Declares a role's access, either `:all` or scoped to authority fields. Used
  inside `read` and `write` blocks.

  ## Options

    * `:scopes` — a list of scope keys (atoms) or `{filter_column, scope_key}`
      pairs. Each must have a matching reader `filter/1`.
    * `:filter` — a static map merged into the compiled filter.
  """
  defmacro role(role, :all) when is_atom(role) do
    quote do
      Module.put_attribute(__MODULE__, @hawk_policy_role_kind, {unquote(role), :all})
    end
  end

  defmacro role(role, opts) when is_atom(role) and is_list(opts) do
    scopes = Keyword.get(opts, :scopes, [])
    filter = opts |> Keyword.get(:filter, %{}) |> literal_option!(__CALLER__)

    quote do
      Module.put_attribute(
        __MODULE__,
        @hawk_policy_role_kind,
        {unquote(role), {:scoped, unquote(scopes), unquote(Macro.escape(filter))}}
      )
    end
  end

  @doc """
  Declares the write policy: `write(:never)`, a flat `write(roles: [...])`, or a
  `do` block of `role/2` entries. See the module docs.
  """
  defmacro write(:never) do
    quote do
      Module.put_attribute(__MODULE__, :hawk_policy_write_declaration, :never)
    end
  end

  defmacro write(do: block), do: quote_write_block([], block)

  defmacro write(opts) when is_list(opts) do
    roles = Keyword.fetch!(opts, :roles)
    restore_roles = Keyword.get(opts, :restore_roles, roles)
    hard_delete_roles = Keyword.get(opts, :hard_delete_roles, roles)
    owned_by = Keyword.get(opts, :owned_by, [])

    quote do
      Module.put_attribute(
        __MODULE__,
        :hawk_policy_write_declaration,
        {:available, unquote(roles), unquote(restore_roles), unquote(hard_delete_roles), unquote(owned_by)}
      )
    end
  end

  @doc """
  Declares scoped write rules with `:restore_roles` or `:hard_delete_roles`
  narrowing those operations.
  """
  defmacro write(opts, do: block) when is_list(opts), do: quote_write_block(opts, block)

  defp quote_write_block(opts, block) do
    case Keyword.keys(opts) -- [:restore_roles, :hard_delete_roles] do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown write policy options #{inspect(unknown)}; declare roles in the block"
    end

    quote do
      @hawk_policy_role_kind :hawk_policy_write_roles
      unquote(block)
      @hawk_policy_role_kind :hawk_policy_read_roles

      Module.put_attribute(
        __MODULE__,
        :hawk_policy_write_declaration,
        {:scoped, unquote(opts[:restore_roles]), unquote(opts[:hard_delete_roles])}
      )
    end
  end

  @doc false
  def scoped_write_allowed?(%Hawk.MutationContext{authority: authority} = context, reader, write_roles, allowed_roles) do
    cond do
      Hawk.Authority.system?(authority) -> true
      Hawk.Authority.readonly?(authority) -> false
      is_list(allowed_roles) and authority.role not in allowed_roles -> false
      true -> in_write_scope?(context, reader, read_filter(authority, write_roles))
    end
  end

  defp in_write_scope?(_context, _reader, :all), do: true
  defp in_write_scope?(_context, _reader, :none), do: false
  defp in_write_scope?(context, reader, filter), do: Hawk.Policy.WriteScope.allowed?(context, reader, filter)

  @doc false
  def write_allowed?(%Hawk.MutationContext{} = context, allowed_roles, ownership)
      when is_list(allowed_roles) and is_list(ownership) do
    authority = context.authority

    cond do
      Hawk.Authority.system?(authority) -> true
      Hawk.Authority.readonly?(authority) -> false
      authority.role in allowed_roles -> owned_by?(context, ownership)
      true -> false
    end
  end

  @doc false
  def owned_by?(_context, []), do: true

  @doc false
  def owned_by?(%Hawk.MutationContext{} = context, ownership) when is_list(ownership) do
    Enum.all?(ownership, fn {field, scope} ->
      with {:ok, scope_value} <- Hawk.Authority.fetch_scope(context.authority, scope),
           {:ok, field_value} <- mutation_field(context, field) do
        field_value == scope_value and stored_field_matches?(context, field, scope_value)
      else
        _missing -> false
      end
    end)
  end

  # A new record has no stored owner. Every other write must start from a record
  # the authority already owns; checking only the resulting value would let a
  # caller claim someone else's record by changing its owner in the same write.
  defp stored_field_matches?(%Hawk.MutationContext{operation: :create}, _field, _scope_value), do: true

  defp stored_field_matches?(%Hawk.MutationContext{model: model}, field, scope_value),
    do: Map.fetch(model, field) == {:ok, scope_value}

  defp mutation_field(%Hawk.MutationContext{} = context, field) when is_atom(field) do
    case Ecto.Changeset.fetch_field(context.changeset, field) do
      {:changes, value} -> {:ok, value}
      {:data, value} -> {:ok, value}
      :error -> Map.fetch(context.model, field)
    end
  end

  defp literal_option!(value, _caller) when is_map(value), do: value

  defp literal_option!(quoted, caller) do
    {value, _binding} = Code.eval_quoted(quoted, [], caller)
    value
  end

  defmacro __before_compile__(env) do
    read_roles =
      env.module
      |> Module.get_attribute(:hawk_policy_read_roles)
      |> Enum.reverse()

    write_declaration = Module.get_attribute(env.module, :hawk_policy_write_declaration)

    write_roles = env.module |> Module.get_attribute(:hawk_policy_write_roles) |> Enum.reverse()
    reader = Module.get_attribute(env.module, :hawk_policy_reader)
    write_functions = write_functions(write_declaration, write_roles, reader)

    quote do
      unquote(write_functions)

      def read_filter(%Hawk.Authority{} = authority) do
        Hawk.Policy.read_filter(authority, unquote(Macro.escape(read_roles)))
      end

      def __hawk_policy__ do
        %{
          read: unquote(Macro.escape(read_roles)),
          write: __hawk_write_mode__(),
          write_roles: unquote(Macro.escape(write_role_metadata(write_declaration, write_roles)))
        }
      end
    end
  end

  defp write_role_metadata({:scoped, _restore_roles, _hard_delete_roles}, write_roles), do: write_roles

  defp write_role_metadata({:available, roles, restore_roles, hard_delete_roles, owned_by}, _write_roles) do
    access = if owned_by == [], do: :unscoped, else: {:owned_by, owned_by}
    (roles ++ restore_roles ++ hard_delete_roles) |> Enum.uniq() |> Enum.map(&{&1, access})
  end

  defp write_role_metadata(_never_or_handwritten, _write_roles), do: []

  defp write_functions({:scoped, restore_roles, hard_delete_roles}, write_roles, reader) do
    operations = [
      create?: nil,
      update?: nil,
      delete?: nil,
      restore?: restore_roles,
      hard_delete?: hard_delete_roles
    ]

    predicates =
      for {predicate, allowed_roles} <- operations do
        quote do
          def unquote(predicate)(%Hawk.MutationContext{} = context) do
            Hawk.Policy.scoped_write_allowed?(
              context,
              unquote(reader),
              unquote(Macro.escape(write_roles)),
              unquote(allowed_roles)
            )
          end
        end
      end

    quote do
      defp __hawk_write_mode__, do: :available
      unquote_splicing(predicates)
    end
  end

  defp write_functions(declaration, _write_roles, _reader), do: write_functions(declaration)

  defp write_functions(nil) do
    quote do
      defp __hawk_write_mode__, do: :available
    end
  end

  defp write_functions(:never) do
    quote do
      defp __hawk_write_mode__, do: :never
      def create?(%Hawk.MutationContext{}), do: false
      def update?(%Hawk.MutationContext{}), do: false
      def delete?(%Hawk.MutationContext{}), do: false
      def restore?(%Hawk.MutationContext{}), do: false
      def hard_delete?(%Hawk.MutationContext{}), do: false
    end
  end

  defp write_functions({:available, roles, restore_roles, hard_delete_roles, owned_by}) do
    quote do
      defp __hawk_write_mode__, do: :available

      def create?(%Hawk.MutationContext{} = context),
        do: Hawk.Policy.write_allowed?(context, unquote(roles), unquote(owned_by))

      def update?(%Hawk.MutationContext{} = context),
        do: Hawk.Policy.write_allowed?(context, unquote(roles), unquote(owned_by))

      def delete?(%Hawk.MutationContext{} = context),
        do: Hawk.Policy.write_allowed?(context, unquote(roles), unquote(owned_by))

      def restore?(%Hawk.MutationContext{} = context),
        do: Hawk.Policy.write_allowed?(context, unquote(restore_roles), unquote(owned_by))

      def hard_delete?(%Hawk.MutationContext{} = context),
        do: Hawk.Policy.write_allowed?(context, unquote(hard_delete_roles), unquote(owned_by))
    end
  end

  @doc false
  def __read_all__!(roles) when is_list(roles) and roles != [] do
    if Enum.all?(roles, &(is_atom(&1) and &1 not in [nil, :_])) do
      roles
    else
      raise ArgumentError, "config :hawk, :read_all must list role atoms, got: #{inspect(roles)}"
    end
  end

  def __read_all__!(_roles) do
    raise ArgumentError, """
    read(:all) needs the application to define which roles :all means, e.g.

        config :hawk, :read_all, [:system, :admin, :teacher, :student]

    Add :public to that list only if anonymous visitors may read every row of
    each resource that uses read(:all).
    """
  end

  @doc false
  def read_filter(%Hawk.Authority{} = authority, read_roles) when is_list(read_roles) do
    case List.keyfind(read_roles, authority.role, 0) do
      {_role, :all} -> :all
      {_role, {:scoped, scopes, filter}} -> scoped_filter(authority, scopes, filter)
      nil -> :none
    end
  end

  defp scoped_filter(authority, scopes, filter) do
    Enum.reduce_while(scopes, filter, fn scope, acc ->
      case fetch_scope(authority, scope) do
        {:ok, filter_key, value} -> {:cont, Map.put(acc, filter_key, value)}
        :error -> {:halt, :none}
      end
    end)
  end

  defp fetch_scope(authority, {filter_key, scope_key}) do
    case Hawk.Authority.fetch_scope(authority, scope_key) do
      {:ok, value} -> {:ok, filter_key, value}
      :error -> :error
    end
  end

  defp fetch_scope(authority, scope) when is_atom(scope) do
    case Hawk.Authority.fetch_scope(authority, scope) do
      {:ok, value} -> {:ok, scope, value}
      :error -> :error
    end
  end
end
