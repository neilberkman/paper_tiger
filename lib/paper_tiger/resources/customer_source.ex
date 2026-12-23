defmodule PaperTiger.Resources.CustomerSource do
  @moduledoc """
  Cards and bank accounts attached to a customer, at the paths Stripe serves
  them.

  ## Endpoints

  - POST   /v1/customers/:customer/sources            - Attach a card or bank account
  - GET    /v1/customers/:customer/sources            - List, optionally filtered by `object`
  - GET    /v1/customers/:customer/sources/:id        - Retrieve
  - POST   /v1/customers/:customer/sources/:id        - Update
  - DELETE /v1/customers/:customer/sources/:id        - Detach
  - POST   /v1/customers/:customer/sources/:id/verify - Verify a bank account

  `/v1/customers/:customer/cards` and `/v1/customers/:customer/bank_accounts`
  are the same endpoints restricted to one kind of object.

  ## The `source` parameter

  Attaching takes `source`: a token ID (`tok_visa`, or one created through
  `POST /v1/tokens`), a `src_` Source ID, or a map of card or bank account
  details with `object` set to `"card"` or `"bank_account"`. The first source
  attached to a customer becomes its `default_source`.
  """

  import PaperTiger.Resource

  alias PaperTiger.Resources.BankAccount
  alias PaperTiger.Resources.Card
  alias PaperTiger.Store.BankAccounts
  alias PaperTiger.Store.Cards
  alias PaperTiger.Store.Customers
  alias PaperTiger.Store.Sources
  alias PaperTiger.Store.Tokens

  @type kind :: :any | :card | :bank_account

  @card_update_fields ~w(address_city address_country address_line1 address_line2 address_state address_zip exp_month exp_year metadata name)a
  @bank_account_update_fields ~w(account_holder_name account_holder_type metadata)a

  @doc """
  Attaches a card or bank account to the customer.
  """
  @spec create(Plug.Conn.t(), String.t(), kind()) :: Plug.Conn.t()
  def create(conn, customer_id, kind \\ :any) do
    with {:ok, customer} <- fetch_customer(customer_id),
         {:ok, source} <- source_param(conn.params, kind),
         {:ok, object} <- attach(customer_id, source, conn.params, kind) do
      make_default_if_first(customer, object)
      maybe_store_idempotency(conn, object)

      object
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, %PaperTiger.Error{} = error} -> error_response(conn, error)
    end
  end

  @doc """
  Retrieves one of the customer's cards or bank accounts.
  """
  @spec retrieve(Plug.Conn.t(), String.t(), String.t(), kind()) :: Plug.Conn.t()
  def retrieve(conn, customer_id, id, kind \\ :any) do
    with {:ok, _customer} <- fetch_customer(customer_id),
         {:ok, object, _store} <- fetch_owned(customer_id, id, kind) do
      object
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, %PaperTiger.Error{} = error} -> error_response(conn, error)
    end
  end

  @doc """
  Updates the fields Stripe lets a caller change: address, expiry, name and
  metadata on a card; account holder and metadata on a bank account.
  """
  @spec update(Plug.Conn.t(), String.t(), String.t(), kind()) :: Plug.Conn.t()
  def update(conn, customer_id, id, kind \\ :any) do
    with {:ok, _customer} <- fetch_customer(customer_id),
         {:ok, object, store} <- fetch_owned(customer_id, id, kind) do
      {:ok, updated} = object |> Map.merge(updates_for(object, conn.params)) |> store.update()

      updated
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, %PaperTiger.Error{} = error} -> error_response(conn, error)
    end
  end

  @doc """
  Detaches a card or bank account. When it was the customer's default source,
  the default moves to another remaining source, or to none.
  """
  @spec delete(Plug.Conn.t(), String.t(), String.t(), kind()) :: Plug.Conn.t()
  def delete(conn, customer_id, id, kind \\ :any) do
    with {:ok, customer} <- fetch_customer(customer_id),
         {:ok, object, store} <- fetch_owned(customer_id, id, kind) do
      :ok = store.delete(id)
      replace_default(customer, id)

      json_response(conn, 200, %{deleted: true, id: id, object: object.object})
    else
      {:error, %PaperTiger.Error{} = error} -> error_response(conn, error)
    end
  end

  @doc """
  Lists the customer's cards and bank accounts, newest first. `object` narrows
  the list to `card`, `bank_account` or `source`.
  """
  @spec list(Plug.Conn.t(), String.t(), kind()) :: Plug.Conn.t()
  def list(conn, customer_id, kind \\ :any) do
    case fetch_customer(customer_id) do
      {:ok, _customer} ->
        url = "/v1/customers/#{customer_id}/#{list_path(kind)}"

        customer_id
        |> owned_objects(kind)
        |> filter_by_object(Map.get(conn.params, :object))
        |> PaperTiger.List.paginate(conn.params |> parse_pagination_params() |> Map.put(:url, url))
        |> then(&json_response(conn, 200, &1))

      {:error, %PaperTiger.Error{} = error} ->
        error_response(conn, error)
    end
  end

  @doc """
  Verifies a bank account from the two microdeposit `amounts`.

  Stripe's test mode sends 32 and 45, so those are the amounts that verify;
  in either order. Anything else is refused, as a wrong guess is.
  """
  @spec verify(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def verify(conn, customer_id, id) do
    with {:ok, _customer} <- fetch_customer(customer_id),
         {:ok, %{object: "bank_account"} = bank_account, _store} <- fetch_owned(customer_id, id, :any),
         :ok <- validate_microdeposits(Map.get(conn.params, :amounts)) do
      {:ok, verified} = bank_account |> Map.put(:status, "verified") |> BankAccounts.update()
      json_response(conn, 200, verified)
    else
      {:ok, _other_object, _store} ->
        error_response(conn, PaperTiger.Error.invalid_request("Only bank accounts can be verified."))

      {:error, %PaperTiger.Error{} = error} ->
        error_response(conn, error)
    end
  end

  ## Private Functions

  @microdeposit_amounts [32, 45]

  defp validate_microdeposits(amounts) when is_list(amounts) do
    case Enum.map(amounts, &to_integer(&1, nil)) do
      [first, second] when is_integer(first) and is_integer(second) ->
        if Enum.sort([first, second]) == @microdeposit_amounts do
          :ok
        else
          error =
            PaperTiger.Error.invalid_request(
              "The amounts provided do not match the amounts that were sent to the bank account."
            )

          {:error, %{error | code: "bank_account_verification_failed"}}
        end

      _not_two_integers ->
        {:error, PaperTiger.Error.invalid_request("Invalid array", :amounts)}
    end
  end

  defp validate_microdeposits(_missing),
    do: {:error, PaperTiger.Error.invalid_request("Missing required parameter", :amounts)}

  defp fetch_customer(customer_id) do
    case Customers.get(customer_id) do
      {:ok, customer} -> {:ok, customer}
      {:error, :not_found} -> {:error, PaperTiger.Error.not_found("customer", customer_id)}
    end
  end

  # Stripe names the parameter `source`. The single-kind paths also take the
  # older `card` and `bank_account` names.
  defp source_param(params, kind) do
    source = Map.get(params, :source) || Map.get(params, legacy_param(kind))

    if source in [nil, ""] do
      {:error, PaperTiger.Error.invalid_request("Missing required parameter", :source)}
    else
      {:ok, source}
    end
  end

  defp legacy_param(:bank_account), do: :bank_account
  defp legacy_param(_kind), do: :card

  defp attach(customer_id, "src_" <> _rest = source_id, _params, :any) do
    case Sources.get(source_id) do
      {:ok, source} -> source |> Map.put(:customer, customer_id) |> Sources.update()
      {:error, :not_found} -> {:error, PaperTiger.Error.not_found("source", source_id)}
    end
  end

  defp attach(customer_id, token_id, params, kind) when is_binary(token_id) do
    case fetch_token(token_id) do
      {:ok, %{used: true}} ->
        error = PaperTiger.Error.invalid_request("You cannot use a Stripe token more than once: #{token_id}.")
        {:error, %{error | code: "token_already_used"}}

      {:ok, %{card: %{} = card} = token} ->
        :card |> insert(customer_id, card, params, kind) |> consume(token)

      {:ok, %{bank_account: %{} = bank_account} = token} ->
        :bank_account |> insert(customer_id, bank_account, params, kind) |> consume(token)

      _not_a_token ->
        {:error, PaperTiger.Error.not_found("token", token_id)}
    end
  end

  defp attach(customer_id, %{} = details, params, kind) do
    case param(details, :object) do
      "bank_account" -> insert(:bank_account, customer_id, details, params, kind)
      _card_or_unset -> insert(:card, customer_id, details, params, kind)
    end
  end

  defp attach(_customer_id, _source, _params, _kind) do
    {:error, PaperTiger.Error.invalid_request("Invalid source", :source)}
  end

  # Stripe's test tokens (`tok_visa` and the rest) exist only once the test
  # token set has been loaded, which nothing else may have done yet.
  defp fetch_token(token_id) do
    with {:error, :not_found} <- Tokens.get(token_id),
         true <- token_id in PaperTiger.TestTokens.token_ids() do
      {:ok, _stats} = PaperTiger.TestTokens.load()
      Tokens.get(token_id)
    end
  end

  # A token is single use. Stripe's named test tokens (`tok_visa` and the
  # rest) are the exception: they can be used any number of times.
  defp consume({:ok, _object} = attached, %{id: token_id} = token) do
    if token_id not in PaperTiger.TestTokens.token_ids() do
      {:ok, _token} = token |> Map.put(:used, true) |> Tokens.update()
    end

    attached
  end

  defp consume(refused, _token), do: refused

  defp insert(object_kind, _customer_id, _details, _params, kind) when kind not in [:any, object_kind] do
    {:error, PaperTiger.Error.invalid_request("The source provided is not a #{object_name(kind)}.", :source)}
  end

  defp insert(:card, customer_id, details, params, _kind) do
    Card.insert_for_customer(customer_id, details, Map.get(params, :metadata))
  end

  defp insert(:bank_account, customer_id, details, params, _kind) do
    BankAccount.insert_for_customer(customer_id, details, Map.get(params, :metadata))
  end

  defp object_name(:card), do: "card"
  defp object_name(:bank_account), do: "bank account"

  defp make_default_if_first(%{default_source: nil} = customer, object) do
    {:ok, _customer} = customer |> Map.put(:default_source, object.id) |> Customers.update()
    :ok
  end

  defp make_default_if_first(customer, object) when not is_map_key(customer, :default_source) do
    make_default_if_first(Map.put(customer, :default_source, nil), object)
  end

  defp make_default_if_first(_customer, _object), do: :ok

  defp replace_default(%{default_source: removed_id} = customer, removed_id) do
    next_default =
      case owned_objects(customer.id, :any) do
        [next | _rest] -> next.id
        [] -> nil
      end

    {:ok, _customer} = customer |> Map.put(:default_source, next_default) |> Customers.update()
    :ok
  end

  defp replace_default(_customer, _removed_id), do: :ok

  # A source that exists but belongs to another customer is reported as
  # missing, as Stripe reports it.
  defp fetch_owned(customer_id, id, kind) do
    kind
    |> stores_for(id)
    |> Enum.find_value(fn store ->
      case store.get(id) do
        {:ok, %{customer: ^customer_id} = object} -> {:ok, object, store}
        _missing_or_not_owned -> nil
      end
    end)
    |> case do
      nil -> {:error, PaperTiger.Error.not_found("source", id)}
      found -> found
    end
  end

  defp stores_for(:card, _id), do: [Cards]
  defp stores_for(:bank_account, _id), do: [BankAccounts]
  defp stores_for(:any, "card_" <> _rest), do: [Cards]
  defp stores_for(:any, "ba_" <> _rest), do: [BankAccounts]
  defp stores_for(:any, "src_" <> _rest), do: [Sources]
  defp stores_for(:any, _id), do: [Cards, BankAccounts, Sources]

  defp owned_objects(customer_id, kind) do
    kind
    |> list_stores()
    |> Enum.flat_map(& &1.find_by(:customer, customer_id))
    |> Enum.sort_by(& &1.created, :desc)
  end

  defp list_stores(:card), do: [Cards]
  defp list_stores(:bank_account), do: [BankAccounts]
  defp list_stores(:any), do: [Cards, BankAccounts, Sources]

  defp list_path(:card), do: "cards"
  defp list_path(:bank_account), do: "bank_accounts"
  defp list_path(:any), do: "sources"

  defp filter_by_object(objects, object) when object in [nil, ""], do: objects
  defp filter_by_object(objects, object), do: Enum.filter(objects, &(&1.object == object))

  # A form-encoded body carries the expiry as strings.
  defp updates_for(%{object: "card"}, params) do
    params
    |> Map.take(@card_update_fields)
    |> Map.new(fn
      {field, value} when field in [:exp_month, :exp_year] -> {field, to_integer(value, value)}
      other -> other
    end)
  end

  defp updates_for(%{object: "bank_account"}, params), do: Map.take(params, @bank_account_update_fields)
  defp updates_for(_source, params), do: Map.take(params, [:metadata])
end
