defmodule PaperTiger.Resources.InvoiceItem do
  @moduledoc """
  Handles InvoiceItem resource endpoints.

  ## Endpoints

  - POST   /v1/invoiceitems      - Create invoice item
  - GET    /v1/invoiceitems/:id  - Retrieve invoice item
  - POST   /v1/invoiceitems/:id  - Update invoice item
  - DELETE /v1/invoiceitems/:id  - Delete invoice item
  - GET    /v1/invoiceitems      - List invoice items

  ## InvoiceItem Object

      %{
        id: "ii_...",
        object: "invoiceitem",
        created: 1234567890,
        customer: "cus_...",
        invoice: "in_..." | nil,
        amount: 2000,
        currency: "usd",
        description: "Premium Plan",
        quantity: 1,
        metadata: %{},
        # ... other fields
      }
  """

  import PaperTiger.Resource

  alias PaperTiger.Resources.Price
  alias PaperTiger.Store.InvoiceItems
  alias PaperTiger.Store.Prices

  @doc """
  Creates a new invoice item.

  ## Required Parameters

  - customer - Customer ID

  One of:
  - amount and currency - Amount in cents and its three-letter ISO currency code
  - pricing[price] (or the older top-level price) - Price ID; the amount is the
    price's unit_amount times quantity, in the price's currency

  ## Optional Parameters

  - invoice - Invoice ID (optional until invoice is finalized)
  - description - Item description
  - quantity - Quantity (default: 1)
  - metadata - Key-value metadata
  """
  @spec create(Plug.Conn.t()) :: Plug.Conn.t()
  def create(conn) do
    with {:ok, _params} <- validate_params(conn.params, [:customer]),
         {:ok, price} <- resolve_price(conn.params),
         invoice_item = build_invoice_item(conn.params, price),
         {:ok, invoice_item} <- InvoiceItems.insert(invoice_item) do
      maybe_store_idempotency(conn, invoice_item)

      invoice_item
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :invalid_params, field} ->
        missing_param_response(conn, field)

      {:error, :price_not_found, price_id} ->
        error_response(conn, PaperTiger.Error.not_found("price", price_id))
    end
  end

  # A price reference replaces amount and currency. `pricing[price]` is the
  # current parameter; the top-level `price` it superseded is still accepted.
  defp resolve_price(params) do
    case param(Map.get(params, :pricing), :price) || Map.get(params, :price) do
      price_id when is_binary(price_id) and price_id != "" ->
        case Prices.get(price_id) do
          {:ok, price} -> {:ok, price}
          {:error, :not_found} -> {:error, :price_not_found, price_id}
        end

      _no_price ->
        with {:ok, _params} <- validate_params(params, [:amount, :currency]), do: {:ok, nil}
    end
  end

  @doc """
  Retrieves an invoice item by ID.
  """
  @spec retrieve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def retrieve(conn, id), do: retrieve_response(conn, InvoiceItems, "invoiceitem", id)

  @doc """
  Updates an invoice item.

  ## Updatable Fields

  - amount
  - description
  - metadata
  - quantity
  """
  @spec update(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def update(conn, id), do: update_response(conn, InvoiceItems, "invoiceitem", id)

  @doc """
  Deletes an invoice item.

  Note: Invoice items can only be deleted if not part of a finalized invoice.

  Returns a deletion confirmation object.
  """
  @spec delete(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def delete(conn, id), do: delete_response(conn, InvoiceItems, "invoiceitem", id)

  @doc """
  Lists all invoice items with pagination.

  ## Parameters

  - limit - Number of items (default: 10, max: 100)
  - starting_after - Cursor for pagination
  - ending_before - Reverse cursor
  - customer - Filter by customer
  - invoice - Filter by invoice
  """
  @spec list(Plug.Conn.t()) :: Plug.Conn.t()
  def list(conn), do: list_response(conn, InvoiceItems)

  ## Private Functions

  defp build_invoice_item(params, %{} = price) do
    quantity = get_integer(params, :quantity, 1)
    unit_amount = Price.unit_amount(price) || 0

    params
    |> Map.merge(%{amount: unit_amount * quantity, currency: price.currency})
    |> build_invoice_item(nil)
    |> Map.merge(%{price: price, unit_amount_excluding_tax: unit_amount})
  end

  defp build_invoice_item(params, nil) do
    # Additional fields
    now = PaperTiger.now()
    amount = get_integer(params, :amount)

    %{
      amount: amount,
      currency: Map.get(params, :currency),
      customer: Map.get(params, :customer),
      date: now,
      description: Map.get(params, :description),
      id: generate_id("ii"),
      invoice: Map.get(params, :invoice),
      livemode: false,
      metadata: Map.get(params, :metadata, %{}),
      object: "invoiceitem",
      period: %{end: nil, start: nil},
      price: %{
        billing_scheme: "per_unit",
        created: PaperTiger.now(),
        currency: Map.get(params, :currency),
        custom_unit_amount: nil,
        id: generate_id("price"),
        livemode: false,
        lookup_key: nil,
        metadata: %{},
        nickname: nil,
        object: "price",
        product: nil,
        recurring: nil,
        tax_behavior: "unspecified",
        tiers_mode: nil,
        type: "one_time",
        unit_amount: amount,
        unit_amount_decimal: nil
      },
      proration: false,
      proration_details: %{credited_items: nil},
      quantity: get_integer(params, :quantity, 1),
      subscription: Map.get(params, :subscription),
      subscription_item: nil,
      type: "invoiceitem",
      unit_amount_excluding_tax: amount
    }
  end
end
