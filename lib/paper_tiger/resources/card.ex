defmodule PaperTiger.Resources.Card do
  @moduledoc """
  Handles Card resource endpoints.

  **DEPRECATED**: Cards are deprecated in favor of PaymentMethod, but still supported
  for backward compatibility.

  ## Endpoints

  Stripe serves a customer's cards under `/v1/customers/:customer/sources`
  and `/v1/customers/:customer/cards`; `PaperTiger.Resources.CustomerSource`
  handles those. The handlers in this module are mounted at `/v1/cards`, a
  PaperTiger-only path with flat parameters that predates them:

  - POST   /v1/cards      - Create card (`customer` in the body)
  - GET    /v1/cards/:id  - Retrieve card
  - POST   /v1/cards/:id  - Update card
  - DELETE /v1/cards/:id  - Delete card
  - GET    /v1/cards      - List cards (`customer` in the query)

  ## Card Object

      %{
        id: "card_...",
        object: "card",
        created: 1234567890,
        customer: "cus_...",
        brand: "Visa",
        last4: "4242",
        exp_month: 12,
        exp_year: 2025,
        fingerprint: "hash...",
        funding: "credit",
        metadata: %{},
        # ... other fields
      }
  """

  import PaperTiger.Resource

  alias PaperTiger.Store.Cards

  @doc """
  Creates a new card (attaches to customer).

  ## Required Parameters

  - customer - Customer ID to attach card to

  ## Optional Parameters

  - source - Token ID or map of card details
  - brand - Card brand (Visa, Mastercard, American Express, Discover)
  - last4 - Last 4 digits
  - exp_month - Expiration month
  - exp_year - Expiration year
  - funding - Funding type (credit, debit, prepaid)
  - metadata - Key-value metadata
  """
  @spec create(Plug.Conn.t()) :: Plug.Conn.t()
  def create(conn) do
    with {:ok, _params} <- validate_params(conn.params, [:customer]),
         card = build_card(conn.params),
         {:ok, card} <- Cards.insert(card) do
      maybe_store_idempotency(conn, card)

      card
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :invalid_params, field} ->
        missing_param_response(conn, field)
    end
  end

  @doc """
  Retrieves a card by ID.
  """
  @spec retrieve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def retrieve(conn, id), do: retrieve_response(conn, Cards, "card", id)

  @doc """
  Updates a card.

  ## Updatable Fields

  - exp_month
  - exp_year
  - metadata
  - address_city
  - address_country
  - address_line1
  - address_line2
  - address_state
  - address_zip
  """
  @spec update(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def update(conn, id), do: update_response(conn, Cards, "card", id)

  @doc """
  Deletes a card (detaches from customer).

  Returns a deletion confirmation object.
  """
  @spec delete(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def delete(conn, id), do: delete_response(conn, Cards, "card", id)

  @doc """
  Lists all cards for a customer with pagination.

  ## Parameters

  - customer - Customer ID (required for filtering)
  - limit - Number of items (default: 10, max: 100)
  - starting_after - Cursor for pagination
  - ending_before - Reverse cursor
  """
  @spec list(Plug.Conn.t()) :: Plug.Conn.t()
  def list(conn) do
    customer_id = Map.get(conn.params, :customer)

    if customer_id do
      pagination_opts = parse_pagination_params(conn.params)

      cards = Cards.find_by(:customer, customer_id)

      paginated_result =
        cards
        |> PaperTiger.List.paginate(Map.put(pagination_opts, :url, "/v1/customers/#{customer_id}/sources"))

      json_response(conn, 200, paginated_result)
    else
      error_response(
        conn,
        PaperTiger.Error.invalid_request("Missing required parameter", "customer")
      )
    end
  end

  @doc """
  Inserts a card for `customer_id` from a token's card or from raw card
  details, as `POST /v1/customers/:customer/sources` receives them.
  """
  @spec insert_for_customer(String.t(), map(), map() | nil) :: {:ok, map()}
  def insert_for_customer(customer_id, details, metadata \\ nil) do
    number = param(details, :number)

    details
    |> take_params(~w(address_city address_country address_line1 address_line2 address_state address_zip
         brand country cvc_check exp_month exp_year fingerprint funding last4 name)a)
    |> put_number_details(number)
    |> Map.update(:brand, "Unknown", &display_brand/1)
    |> Map.merge(%{customer: customer_id, metadata: metadata || %{}})
    |> build_card()
    |> Cards.insert()
  end

  # A card object names its brand for display ("Visa", "MasterCard"), where a
  # payment method uses the lowercase identifier the test tokens carry.
  @display_brands %{
    "amex" => "American Express",
    "diners" => "Diners Club",
    "discover" => "Discover",
    "jcb" => "JCB",
    "mastercard" => "MasterCard",
    "unionpay" => "UnionPay",
    "visa" => "Visa"
  }

  defp display_brand(brand) when is_binary(brand), do: Map.get(@display_brands, String.downcase(brand), brand)
  defp display_brand(_brand), do: "Unknown"

  defp take_params(details, fields) do
    for field <- fields, value = param(details, field), !is_nil(value), into: %{}, do: {field, value}
  end

  defp put_number_details(attrs, number) when is_binary(number) and number != "" do
    attrs
    |> Map.put_new(:last4, String.slice(number, -4..-1//1))
    |> Map.put_new(:brand, brand_for_number(number))
  end

  defp put_number_details(attrs, _number), do: attrs

  defp brand_for_number("4" <> _rest), do: "Visa"
  defp brand_for_number("5" <> _rest), do: "MasterCard"
  defp brand_for_number("3" <> _rest), do: "American Express"
  defp brand_for_number("6" <> _rest), do: "Discover"
  defp brand_for_number(_number), do: "Unknown"

  ## Private Functions

  defp build_card(params) do
    # Additional fields
    %{
      address_city: Map.get(params, :address_city),
      address_country: Map.get(params, :address_country),
      address_line1: Map.get(params, :address_line1),
      address_line2: Map.get(params, :address_line2),
      address_state: Map.get(params, :address_state),
      address_zip: Map.get(params, :address_zip),
      brand: Map.get(params, :brand, "Visa"),
      country: Map.get(params, :country),
      created: PaperTiger.now(),
      customer: Map.get(params, :customer),
      cvc_check: Map.get(params, :cvc_check),
      dynamic_last4: Map.get(params, :dynamic_last4),
      empty: Map.get(params, :empty),
      exp_check: Map.get(params, :exp_check),
      exp_month: Map.get(params, :exp_month),
      exp_year: Map.get(params, :exp_year),
      fingerprint: Map.get(params, :fingerprint, generate_fingerprint()),
      funding: Map.get(params, :funding, "credit"),
      id: generate_id("card"),
      last4: Map.get(params, :last4),
      livemode: false,
      metadata: Map.get(params, :metadata, %{}),
      name: Map.get(params, :name),
      object: "card",
      tokenization_method: Map.get(params, :tokenization_method),
      wallet: Map.get(params, :wallet)
    }
  end

  defp generate_fingerprint do
    :crypto.hash(:sha256, "#{:os.system_time(:millisecond)}#{:rand.uniform(1_000_000)}")
    |> Base.encode16(case: :lower)
    |> String.slice(0..31)
  end
end
