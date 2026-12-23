defmodule PaperTiger.Store do
  @moduledoc """
  Shared behavior for all ETS-backed resource stores.

  Provides GenServer-wrapped ETS storage with:
  - Concurrent reads (direct ETS access)
  - Serialized writes (through GenServer)
  - Common CRUD operations
  - Pagination support
  - Test isolation via namespacing (see `PaperTiger.Test`)

  ## Usage

      defmodule PaperTiger.Store.Customers do
        use PaperTiger.Store,
          table: :paper_tiger_customers,
          resource: "customer"

        # Optionally add resource-specific queries on top of find_by/2
        def find_active_by_email(email) when is_binary(email) do
          Enum.filter(find_by(:email, email), & &1.active)
        end
      end

  This generates all standard store functions:
  - `get/1`, `get_owned/3`, `list/1`, `count/0`, `find_by/2` (reads - direct ETS)
  - `insert/1`, `update/1`, `delete/1`, `mutate_owned/3`, `clear/0`
    (writes - via GenServer)
  - `clear_namespace/1` (for test cleanup)
  - GenServer callbacks

  ## Options

  - `:table` - ETS table name (required)
  - `:resource` - singular resource name (required)
  - `:prefix` - ID prefix
  - `:plural` - plural name, default `"\#{resource}s"`
  - `:url_path` - list URL, default `"/v1/\#{plural}"`
  - `:shape` - `{Module, :function}` applied to each item by `insert/1` and
    `update/1` before it is stored. See `PaperTiger.Shapes`.

  ## Namespacing

  All data is stored with a composite key `{namespace, id}` where namespace
  is either `:global` (default) or the PID of the test process when using
  `PaperTiger.Test.checkout_paper_tiger/1`.

  This allows concurrent tests to have isolated data without interference.
  """

  defmacro __using__(opts) do
    table = Keyword.fetch!(opts, :table)
    resource = Keyword.fetch!(opts, :resource)
    prefix = Keyword.get(opts, :prefix)
    plural = Keyword.get(opts, :plural, "#{resource}s")
    url_path = Keyword.get(opts, :url_path, "/v1/#{plural}")
    shape = Keyword.get(opts, :shape)

    [
      quote_module_setup(table, resource, prefix, plural, url_path),
      quote_shape(shape),
      quote_read_functions(table, resource, plural, url_path),
      quote_owned_read_function(resource),
      quote_write_functions(resource, plural),
      quote_namespace_functions(table, plural),
      quote_callbacks(table, resource, plural)
    ]
  end

  # `shape: {Module, :function}` names a function applied to every item on
  # its way into the store, so what is stored (and so what responses, events
  # and expansions carry) always has the fields that function derives. The
  # function must be idempotent: an item is shaped again on each update.
  defp quote_shape(nil) do
    quote do
      defp shape(item), do: item
    end
  end

  defp quote_shape({module, function}) do
    quote do
      defp shape(item), do: unquote(module).unquote(function)(item)
    end
  end

  defp quote_module_setup(table, resource, prefix, plural, url_path) do
    quote do
      use GenServer

      alias PaperTiger.Store.Ownership

      require Logger

      @table unquote(table)
      @resource unquote(resource)
      @prefix unquote(prefix)
      @plural unquote(plural)
      @url_path unquote(url_path)

      @doc """
      Starts the #{unquote(resource)} store GenServer.
      """
      @spec start_link(keyword()) :: GenServer.on_start()
      def start_link(opts \\ []) do
        GenServer.start_link(__MODULE__, opts, name: __MODULE__)
      end

      @doc """
      Returns the ETS table name for this store.
      """
      @spec table_name() :: atom()
      def table_name, do: @table

      @doc """
      Returns the ID prefix for this resource.
      """
      @spec prefix() :: String.t() | nil
      def prefix, do: @prefix

      # Returns the current namespace for data isolation
      defp current_namespace do
        PaperTiger.Connect.storage_namespace()
      end
    end
  end

  defp quote_read_functions(table, resource, plural, url_path) do
    quote do
      @doc """
      Retrieves a #{unquote(resource)} by ID.

      **Direct ETS access** - does not go through GenServer.
      Data is scoped to the current test namespace.
      """
      @spec get(String.t()) :: {:ok, map()} | {:error, :not_found}
      def get(id) when is_binary(id) do
        namespace = current_namespace()
        key = {namespace, id}

        case :ets.lookup(unquote(table), key) do
          [{^key, item}] -> {:ok, item}
          [] -> {:error, :not_found}
        end
      end

      @doc """
      Lists all #{unquote(plural)} with optional pagination.

      **Direct ETS access** - does not go through GenServer.
      Data is scoped to the current test namespace.

      ## Options

      - `:limit` - Number of items (default: 10, max: 100)
      - `:starting_after` - Cursor for pagination
      - `:ending_before` - Reverse cursor
      """
      @spec list(keyword() | map()) :: PaperTiger.List.t()
      def list(opts \\ %{}) do
        opts = if is_list(opts), do: Map.new(opts), else: opts
        namespace = current_namespace()

        # Match only items in current namespace
        :ets.match_object(unquote(table), {{namespace, :_}, :_})
        |> Enum.map(fn {_key, item} -> item end)
        |> PaperTiger.List.paginate(Map.put(opts, :url, unquote(url_path)))
      end

      @doc """
      Counts total #{unquote(plural)} in current namespace.

      **Direct ETS access** - does not go through GenServer.
      """
      @spec count() :: non_neg_integer()
      def count do
        namespace = current_namespace()

        :ets.match_object(unquote(table), {{namespace, :_}, :_})
        |> length()
      end

      @doc """
      Finds all #{unquote(plural)} in the current namespace whose `field` equals `value`.

      **Direct ETS access** - does not go through GenServer.
      Returns an empty list when `value` is `nil`, since a nil reference never
      identifies a parent resource.

      ## Examples

          find_by(:customer, "cus_123")
          find_by(:status, "active")
      """
      @spec find_by(atom(), term()) :: [map()]
      def find_by(field, value) when is_atom(field) do
        if is_nil(value) do
          []
        else
          # Rows are selected by namespace and compared with strict equality
          # rather than placing `value` in the ETS match pattern, where a map
          # would match partially and atoms like :_ would act as wildcards.
          namespace = current_namespace()

          :ets.match_object(unquote(table), {{namespace, :_}, :_})
          |> Enum.map(fn {_key, item} -> item end)
          |> Enum.filter(fn item -> Map.get(item, field) === value end)
        end
      end
    end
  end

  defp quote_owned_read_function(resource) do
    quote do
      @doc """
      Retrieves a #{unquote(resource)} only when it belongs to the given owner.

      Missing resources and resources owned by a different parent both return
      `{:error, :not_found}` so nested endpoints do not disclose foreign IDs.
      """
      @spec get_owned(String.t(), atom(), term()) :: {:ok, map()} | {:error, :not_found}
      def get_owned(id, owner_field, owner_id) when is_binary(id) and is_atom(owner_field) do
        case get(id) do
          {:ok, item} ->
            if Map.get(item, owner_field) == owner_id,
              do: {:ok, item},
              else: {:error, :not_found}

          {:error, :not_found} = error ->
            error
        end
      end
    end
  end

  defp quote_write_functions(resource, _plural) do
    quote do
      @doc """
      Inserts a #{unquote(resource)} into the store.

      **Serialized write** - goes through GenServer to prevent race conditions.
      Data is scoped to the current test namespace.
      """
      @spec insert(map()) :: {:ok, map()}
      def insert(item) when is_map(item) do
        namespace = current_namespace()
        GenServer.call(__MODULE__, {:insert, namespace, shape(item)})
      end

      @doc """
      Updates a #{unquote(resource)} in the store.

      **Serialized write** - goes through GenServer.
      Data is scoped to the current test namespace.
      """
      @spec update(map()) :: {:ok, map()}
      def update(item) when is_map(item) do
        namespace = current_namespace()
        GenServer.call(__MODULE__, {:update, namespace, shape(item)})
      end

      @doc """
      Deletes a #{unquote(resource)} from the store.

      **Serialized write** - goes through GenServer.
      Data is scoped to the current test namespace.
      """
      @spec delete(String.t()) :: :ok
      def delete(id) when is_binary(id) do
        namespace = current_namespace()
        GenServer.call(__MODULE__, {:delete, namespace, id})
      end

      @doc """
      Validates and applies child-resource mutations in one serialized store call.

      Every operation is checked before any write occurs. Inserts must use new
      IDs, updates and deletes must target existing resources owned by
      `owner_id`, and an ID may appear only once in the batch.
      """
      @spec mutate_owned(atom(), term(), [{:insert | :update, map()} | {:delete, String.t()}]) ::
              :ok
              | {:error, {:already_exists | :duplicate_operation | :not_found | :not_owned, String.t()}}
      def mutate_owned(owner_field, owner_id, operations)
          when is_atom(owner_field) and is_list(operations) do
        namespace = current_namespace()
        GenServer.call(__MODULE__, {:mutate_owned, namespace, owner_field, owner_id, operations})
      end

      @doc """
      Clears all #{unquote(resource)}s from the store (all namespaces).

      **Serialized write** - goes through GenServer.

      Useful for test cleanup. Note: This clears ALL data, not just
      the current namespace. For namespace-specific cleanup, use
      `clear_namespace/1`.
      """
      @spec clear() :: :ok
      def clear do
        GenServer.call(__MODULE__, :clear)
      end
    end
  end

  defp quote_namespace_functions(table, plural) do
    quote do
      @doc """
      Lists every storage namespace that currently holds #{unquote(plural)}.

      **Direct ETS access** - does not go through GenServer.
      """
      @spec namespaces() :: [PaperTiger.Connect.storage_namespace()]
      def namespaces do
        unquote(table)
        |> :ets.select([{{{:"$1", :_}, :_}, [], [:"$1"]}])
        |> Enum.uniq()
      end

      @doc """
      Clears all #{unquote(plural)} for a specific namespace.

      Used by `PaperTiger.Test` to clean up after each test.
      """
      @spec clear_namespace(pid() | :global | {pid() | :global, String.t()}) :: :ok
      def clear_namespace(namespace) do
        GenServer.call(__MODULE__, {:clear_namespace, namespace})
      end

      @doc """
      Returns all items in a specific namespace.

      Useful for debugging test isolation.
      """
      @spec list_namespace(pid() | :global | {pid() | :global, String.t()}) :: [map()]
      def list_namespace(namespace) do
        :ets.match_object(unquote(table), {{namespace, :_}, :_})
        |> Enum.map(fn {_key, item} -> item end)
      end
    end
  end

  defp quote_callbacks(table, _resource, _plural) do
    quote do
      @impl true
      def init(_opts) do
        :ets.new(unquote(table), [
          :set,
          :public,
          :named_table,
          read_concurrency: true,
          write_concurrency: false
        ])

        Logger.debug("#{__MODULE__} started")
        {:ok, %{}}
      end

      @impl true
      def handle_call({:insert, namespace, item}, _from, state) do
        key = {namespace, item.id}
        :ets.insert(unquote(table), {key, item})
        {:reply, {:ok, item}, state}
      end

      def handle_call({:update, namespace, item}, _from, state) do
        key = {namespace, item.id}
        :ets.insert(unquote(table), {key, item})
        {:reply, {:ok, item}, state}
      end

      def handle_call({:delete, namespace, id}, _from, state) do
        key = {namespace, id}
        :ets.delete(unquote(table), key)
        {:reply, :ok, state}
      end

      def handle_call({:mutate_owned, namespace, owner_field, owner_id, operations}, _from, state) do
        result =
          Ownership.mutate(
            unquote(table),
            namespace,
            owner_field,
            owner_id,
            operations
          )

        {:reply, result, state}
      end

      def handle_call(:clear, _from, state) do
        :ets.delete_all_objects(unquote(table))
        {:reply, :ok, state}
      end

      def handle_call({:clear_namespace, namespace}, _from, state) do
        # Delete all entries matching the namespace
        :ets.match_delete(unquote(table), {{namespace, :_}, :_})
        :ets.match_delete(unquote(table), {{{namespace, :_}, :_}, :_})
        {:reply, :ok, state}
      end

      @impl true
      def terminate(_reason, _state) do
        :ok
      end

      defoverridable init: 1,
                     handle_call: 3,
                     terminate: 2,
                     get: 1,
                     get_owned: 3,
                     list: 1,
                     count: 0,
                     insert: 1,
                     update: 1,
                     delete: 1,
                     mutate_owned: 3,
                     clear: 0,
                     clear_namespace: 1,
                     list_namespace: 1
    end
  end
end
