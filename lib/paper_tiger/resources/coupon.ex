defmodule PaperTiger.Resources.Coupon do
  @moduledoc """
  Handles Coupon resource endpoints.

  ## Endpoints

  - POST   /v1/coupons      - Create coupon
  - GET    /v1/coupons/:id  - Retrieve coupon
  - POST   /v1/coupons/:id  - Update coupon
  - DELETE /v1/coupons/:id  - Delete coupon
  - GET    /v1/coupons      - List coupons

  ## Coupon Object

      %{
        id: "SUMMER20",
        object: "coupon",
        created: 1234567890,
        percent_off: 20,
        amount_off: nil,
        currency: nil,
        duration: "forever",
        duration_in_months: nil,
        metadata: %{},
        max_redemptions: nil,
        redeem_by: nil,
        # ... other fields
      }
  """

  import PaperTiger.Resource

  alias PaperTiger.Store.Coupons

  @doc """
  Creates a new coupon.

  ## Required Parameters

  One of:
  - percent_off - Percentage discount (e.g., 20 for 20% off)
  - amount_off - Amount discount in cents (requires currency)

  ## Optional Parameters

  - id - Coupon code (e.g., "SUMMER20"); generated when omitted
  - duration - "forever", "once", or "repeating" (default "once")
  - currency - Three-letter ISO currency code (required if amount_off)
  - duration_in_months - Number of months (required if duration="repeating")
  - metadata - Key-value metadata
  - max_redemptions - Maximum number of times coupon can be redeemed
  - redeem_by - Unix timestamp after which coupon cannot be redeemed
  """
  @spec create(Plug.Conn.t()) :: Plug.Conn.t()
  def create(conn) do
    with {:ok, _params} <- validate_discount(conn.params),
         {:ok, _params} <- validate_coupon_duration(conn.params),
         coupon = build_coupon(conn.params),
         {:ok, coupon} <- Coupons.insert(coupon) do
      maybe_store_idempotency(conn, coupon)

      coupon
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :invalid_discount} ->
        error_response(
          conn,
          PaperTiger.Error.invalid_request("Must provide either percent_off or amount_off")
        )

      {:error, :invalid_amount_off} ->
        error_response(
          conn,
          PaperTiger.Error.invalid_request("amount_off requires currency to be specified")
        )

      {:error, :invalid_duration} ->
        error_response(
          conn,
          PaperTiger.Error.invalid_request("duration_in_months required for duration=repeating")
        )
    end
  end

  @doc """
  Retrieves a coupon by ID.
  """
  @spec retrieve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def retrieve(conn, id), do: retrieve_response(conn, Coupons, "coupon", id)

  @doc """
  Updates a coupon.

  Note: Coupons are mostly immutable. Only metadata can be updated.

  ## Updatable Fields

  - metadata
  """
  @spec update(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def update(conn, id) do
    update_response(conn, Coupons, "coupon", id, [
      :id,
      :object,
      :created,
      :percent_off,
      :amount_off,
      :currency,
      :duration,
      :duration_in_months,
      :max_redemptions,
      :redeem_by
    ])
  end

  @doc """
  Deletes a coupon.

  Returns a deletion confirmation object.
  """
  @spec delete(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def delete(conn, id), do: delete_response(conn, Coupons, "coupon", id)

  @doc """
  Lists all coupons with pagination.

  ## Parameters

  - limit - Number of items (default: 10, max: 100)
  - starting_after - Cursor for pagination
  - ending_before - Reverse cursor
  """
  @spec list(Plug.Conn.t()) :: Plug.Conn.t()
  def list(conn), do: list_response(conn, Coupons)

  ## Private Functions

  # Additional fields
  defp build_coupon(params) do
    %{
      amount_off: get_integer_or_nil(params, :amount_off),
      created: PaperTiger.now(),
      currency: Map.get(params, :currency),
      duration: Map.get(params, :duration) || "once",
      duration_in_months: get_integer_or_nil(params, :duration_in_months),
      id: coupon_id(params),
      livemode: false,
      max_redemptions: get_integer_or_nil(params, :max_redemptions),
      metadata: Map.get(params, :metadata, %{}),
      name: Map.get(params, :name),
      object: "coupon",
      percent_off: get_integer_or_nil(params, :percent_off),
      redeem_by: get_integer_or_nil(params, :redeem_by),
      valid: true
    }
  end

  @generated_id_alphabet ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

  # Stripe generates an unprefixed 8-character code when `id` is omitted.
  defp coupon_id(%{id: id}) when is_binary(id) and id != "", do: id

  defp coupon_id(_params) do
    for _ <- 1..8, into: "", do: <<Enum.random(@generated_id_alphabet)>>
  end

  # Like get_integer but returns nil instead of 0 for missing values
  defp get_integer_or_nil(params, key) do
    case Map.get(params, key) do
      nil -> nil
      value -> to_integer(value)
    end
  end

  defp validate_discount(params) do
    percent_off = Map.get(params, :percent_off)
    amount_off = Map.get(params, :amount_off)

    cond do
      not is_nil(percent_off) ->
        {:ok, params}

      not is_nil(amount_off) ->
        if is_nil(Map.get(params, :currency)) do
          {:error, :invalid_amount_off}
        else
          {:ok, params}
        end

      true ->
        {:error, :invalid_discount}
    end
  end

  defp validate_coupon_duration(params) do
    duration = Map.get(params, :duration)

    if duration == "repeating" and is_nil(Map.get(params, :duration_in_months)) do
      {:error, :invalid_duration}
    else
      {:ok, params}
    end
  end
end
