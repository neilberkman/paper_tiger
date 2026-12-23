defmodule PaperTiger.Resources.BankAccount do
  @moduledoc """
  Handles BankAccount resource endpoints.

  ## Endpoints

  Stripe serves a customer's bank accounts under
  `/v1/customers/:customer/sources` and `/v1/customers/:customer/bank_accounts`;
  `PaperTiger.Resources.CustomerSource` handles those. The handlers in this
  module are mounted at `/v1/bank_accounts`, a PaperTiger-only path with flat
  parameters that predates them:

  - POST   /v1/bank_accounts      - Create bank account (`customer` in the body)
  - GET    /v1/bank_accounts/:id  - Retrieve bank account
  - POST   /v1/bank_accounts/:id  - Update bank account
  - DELETE /v1/bank_accounts/:id  - Delete bank account
  - GET    /v1/bank_accounts      - List bank accounts

  ## BankAccount Object

      %{
        id: "ba_...",
        object: "bank_account",
        created: 1234567890,
        customer: "cus_...",
        account_holder_name: "John Doe",
        account_holder_type: "individual",
        bank_name: "Chase Bank",
        country: "US",
        currency: "usd",
        fingerprint: "abcdef1234567890",
        last4: "6789",
        routing_number: "110000000",
        status: "verified",
        metadata: %{},
        # ... other fields
      }
  """

  import PaperTiger.Resource

  alias PaperTiger.Store.BankAccounts

  @doc """
  Creates a new bank account.

  ## Required Parameters

  - customer - Customer ID this bank account belongs to
  - routing_number - Bank routing number
  - account_number - Bank account number

  ## Optional Parameters

  - account_holder_name - Name of account holder
  - account_holder_type - Type of account holder ("individual" or "company")
  - bank_name - Name of the bank
  - country - Country code (default: "US")
  - currency - Currency code (default: "usd")
  - metadata - Key-value metadata
  """
  @spec create(Plug.Conn.t()) :: Plug.Conn.t()
  def create(conn) do
    with {:ok, _params} <-
           validate_params(conn.params, [:customer, :routing_number, :account_number]),
         bank_account = build_bank_account(conn.params),
         {:ok, bank_account} <- BankAccounts.insert(bank_account) do
      maybe_store_idempotency(conn, bank_account)

      bank_account
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :invalid_params, field} ->
        missing_param_response(conn, field)
    end
  end

  @doc """
  Retrieves a bank account by ID.
  """
  @spec retrieve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def retrieve(conn, id), do: retrieve_response(conn, BankAccounts, "bank_account", id)

  @doc """
  Updates a bank account.

  ## Updatable Fields

  - account_holder_name
  - account_holder_type
  - metadata
  """
  @spec update(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def update(conn, id) do
    update_response(conn, BankAccounts, "bank_account", id, [
      :id,
      :object,
      :created,
      :customer,
      :routing_number,
      :account_number,
      :bank_name,
      :country,
      :currency,
      :fingerprint,
      :last4,
      :status
    ])
  end

  @doc """
  Deletes a bank account.

  Returns a deletion confirmation object.
  """
  @spec delete(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def delete(conn, id), do: delete_response(conn, BankAccounts, "bank_account", id)

  @doc """
  Lists all bank accounts for a customer with pagination.

  ## Parameters

  - limit - Number of items (default: 10, max: 100)
  - starting_after - Cursor for pagination
  - ending_before - Reverse cursor
  """
  @spec list(Plug.Conn.t()) :: Plug.Conn.t()
  def list(conn), do: list_response(conn, BankAccounts)

  ## Private Functions

  @doc """
  Inserts a bank account for `customer_id` from a token's bank account or
  from raw account details, as `POST /v1/customers/:customer/sources`
  receives them. An account attached this way starts unverified, unless the
  token it came from says otherwise.
  """
  @spec insert_for_customer(String.t(), map(), map() | nil) :: {:ok, map()}
  def insert_for_customer(customer_id, details, metadata \\ nil) do
    fields = ~w(account_holder_name account_holder_type account_number bank_name country currency routing_number)a
    attrs = for field <- fields, value = param(details, field), !is_nil(value), into: %{}, do: {field, value}

    bank_account =
      attrs
      |> Map.merge(%{customer: customer_id, metadata: metadata || %{}})
      |> build_bank_account()
      |> Map.put(:status, param(details, :status, "new"))

    # A token carries the last four digits, not the account number.
    bank_account =
      case param(details, :last4) do
        nil -> bank_account
        last4 -> Map.put(bank_account, :last4, last4)
      end

    BankAccounts.insert(bank_account)
  end

  defp build_bank_account(params) do
    # Additional fields
    account_number = Map.get(params, :account_number, "")
    last4_digits = String.slice(account_number, -4..-1)

    fingerprint =
      :crypto.hash(:sha256, "#{Map.get(params, :routing_number)}#{account_number}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    %{
      account_holder_name: Map.get(params, :account_holder_name),
      account_holder_type: Map.get(params, :account_holder_type, "individual"),
      account_number: Map.get(params, :account_number),
      bank_name: Map.get(params, :bank_name),
      country: Map.get(params, :country, "US"),
      created: PaperTiger.now(),
      currency: Map.get(params, :currency, "usd"),
      customer: Map.get(params, :customer),
      fingerprint: fingerprint,
      id: generate_id("ba"),
      last4: last4_digits,
      livemode: false,
      metadata: Map.get(params, :metadata, %{}),
      object: "bank_account",
      routing_number: Map.get(params, :routing_number),
      status: "new"
    }
  end
end
