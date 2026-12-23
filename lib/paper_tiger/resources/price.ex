defmodule PaperTiger.Resources.Price do
  @moduledoc """
  Handles Price resource endpoints.

  ## Endpoints

  - POST   /v1/prices      - Create price
  - GET    /v1/prices/:id  - Retrieve price
  - POST   /v1/prices/:id  - Update price
  - GET    /v1/prices      - List prices

  Note: Prices cannot be deleted (Stripe API limitation).

  ## Price Object

      %{
        id: "price_...",
        object: "price",
        created: 1234567890,
        active: true,
        currency: "usd",
        unit_amount: 2000,  # $20.00
        recurring: %{
          interval: "month",
          interval_count: 1
        },
        product: "prod_...",
        # ... other fields
      }
  """

  import PaperTiger.Resource

  alias PaperTiger.ListFilters
  alias PaperTiger.Resources.Product
  alias PaperTiger.Store.Plans
  alias PaperTiger.Store.Prices
  alias PaperTiger.Store.Products

  @doc """
  Creates a new price.

  ## Required Parameters

  - currency - Three-letter ISO currency code (e.g., "usd")
  - product - Product ID this price belongs to

  One of:
  - unit_amount - Price in cents (e.g., 2000 for $20.00)
  - unit_amount_decimal - Price as decimal string

  ## Optional Parameters

  - id - Custom ID (must start with "price_"). Useful for seeding deterministic data.
  - active - Whether price is active (default: true)
  - metadata - Key-value metadata
  - recurring - Recurring billing config (interval, interval_count)
  - billing_scheme - Pricing model (per_unit, tiered)
  - tiers - Tiered pricing configuration
  - tiers_mode - Tiering mode (graduated, volume)
  """
  @spec create(Plug.Conn.t()) :: Plug.Conn.t()
  def create(conn) do
    with {:ok, _params} <- validate_params(conn.params, [:currency]),
         {:ok, params} <- resolve_product(conn.params),
         price = build_price(params),
         {:ok, price} <- Prices.insert(price) do
      maybe_store_idempotency(conn, price)
      # Stripe auto-creates a Plan for recurring prices (legacy compatibility)
      # The Plan ID matches the Price ID
      ## Private Functions

      maybe_create_plan_for_recurring_price(price)

      # Additional fields
      :telemetry.execute([:paper_tiger, :price, :created], %{}, %{object: price})

      price
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :invalid_params, field} ->
        missing_param_response(conn, field)
    end
  end

  @inline_price_fields ~w(currency metadata product recurring tax_behavior unit_amount unit_amount_decimal)a

  @doc """
  Checks a `price_data` block, as subscription items accept in place of
  `price`. `param` is the block's parameter path, used in the error.
  """
  @spec validate_inline(map(), String.t()) :: :ok | {:error, PaperTiger.Error.t()}
  def validate_inline(price_data, param) when is_map(price_data) do
    missing =
      Enum.find([:currency, :product, :recurring], fn field ->
        param(price_data, field) in [nil, ""]
      end)

    if missing do
      {:error, PaperTiger.Error.invalid_request("Missing required parameter", "#{param}[#{missing}]")}
    else
      with :ok <- validate_inline_product(param(price_data, :product), param),
           :ok <- validate_inline_interval(param(param(price_data, :recurring), :interval), param),
           {:ok, _unit_amount} <- inline_unit_amount(price_data, param) do
        :ok
      end
    end
  end

  defp validate_inline_product(product_id, param) do
    case Products.get(to_string(product_id)) do
      {:ok, _product} ->
        :ok

      {:error, :not_found} ->
        {:error, %{PaperTiger.Error.not_found("product", product_id) | param: "#{param}[product]"}}
    end
  end

  defp validate_inline_interval(interval, _param) when interval in ~w(day week month year), do: :ok

  defp validate_inline_interval(interval, param) when interval in [nil, ""] do
    {:error, PaperTiger.Error.invalid_request("Missing required parameter", "#{param}[recurring][interval]")}
  end

  defp validate_inline_interval(_interval, param) do
    error = PaperTiger.Error.invalid_request("Invalid interval: must be one of day, month, week, or year")
    {:error, %{error | param: "#{param}[recurring][interval]"}}
  end

  @doc """
  Inserts the Price that a `price_data` block which passed `validate_inline/2`
  describes. Stripe creates these archived, so they are not offered for reuse.
  The caller emits the `created` event once its own request has succeeded.
  """
  @spec insert_inline(map()) :: map()
  def insert_inline(price_data) when is_map(price_data) do
    params =
      for field <- @inline_price_fields, value = param(price_data, field), !is_nil(value), into: %{}, do: {field, value}

    {:ok, unit_amount} = inline_unit_amount(price_data, "price_data")

    {:ok, price} =
      params
      |> Map.merge(%{active: false, unit_amount: unit_amount})
      |> build_price()
      |> Prices.insert()

    maybe_create_plan_for_recurring_price(price)
    price
  end

  @doc """
  Removes a price inserted by `insert_inline/1` whose request was then refused.
  """
  @spec discard_inline(map()) :: :ok
  def discard_inline(%{id: id}) do
    :ok = Prices.delete(id)
    :ok = Plans.delete(id)
  end

  @doc """
  The whole minor units a price charges per unit: its `unit_amount`, or its
  `unit_amount_decimal` rounded when that is the only one set.
  """
  @spec unit_amount(map()) :: integer() | nil
  def unit_amount(price) do
    case Map.get(price, :unit_amount) do
      nil -> decimal_to_integer(Map.get(price, :unit_amount_decimal))
      unit_amount -> unit_amount
    end
  end

  # `unit_amount_decimal` is accepted in place of `unit_amount`; amounts are
  # tracked in whole minor units, so a fractional value is rounded.
  defp inline_unit_amount(price_data, param) do
    case {param(price_data, :unit_amount), param(price_data, :unit_amount_decimal)} do
      {nil, nil} ->
        {:error, PaperTiger.Error.invalid_request("Missing required parameter", "#{param}[unit_amount]")}

      {nil, decimal} ->
        parsed_amount(decimal_to_integer(decimal), decimal, "#{param}[unit_amount_decimal]", "decimal")

      {unit_amount, _decimal} ->
        parsed_amount(strict_integer(unit_amount), unit_amount, "#{param}[unit_amount]", "integer")
    end
  end

  defp parsed_amount(nil, given, param, kind) do
    {:error, %{PaperTiger.Error.invalid_request("Invalid #{kind}: #{given}") | param: param}}
  end

  defp parsed_amount(amount, _given, _param, _kind), do: {:ok, amount}

  defp strict_integer(value) when is_integer(value), do: value

  defp strict_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _not_an_integer -> nil
    end
  end

  defp strict_integer(_value), do: nil

  defp decimal_to_integer(value) when is_binary(value) do
    case Float.parse(value) do
      {float, ""} -> round(float)
      _not_a_number -> nil
    end
  end

  defp decimal_to_integer(value) when is_number(value), do: round(value)
  defp decimal_to_integer(_value), do: nil

  # Stripe accepts `product_data` in place of `product` and creates the product
  # in the same request.
  defp resolve_product(%{product: product} = params) when is_binary(product) and product != "", do: {:ok, params}

  defp resolve_product(%{product_data: %{} = product_data} = params) do
    case Product.create_from_data(product_data) do
      {:ok, product} -> {:ok, params |> Map.delete(:product_data) |> Map.put(:product, product.id)}
      {:error, :invalid_params, field} -> {:error, :invalid_params, "product_data[#{field}]"}
    end
  end

  defp resolve_product(_params), do: {:error, :invalid_params, :product}

  @doc """
  Retrieves a price by ID.
  """
  @spec retrieve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def retrieve(conn, id), do: retrieve_response(conn, Prices, "price", id)

  @doc """
  Updates a price.

  Note: Prices can only have limited fields updated.

  ## Updatable Fields

  - active
  - metadata
  - nickname
  """
  @spec update(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def update(conn, id) do
    update_response(conn, Prices, "price", id, [:id, :object, :created, :currency, :product, :unit_amount, :recurring])
  end

  @doc """
  Lists all prices with pagination.

  ## Parameters

  - limit - Number of items (default: 10, max: 100)
  - starting_after - Cursor for pagination
  - ending_before - Reverse cursor
  - active - Filter by active status
  - currency - Filter by currency
  - product - Filter by product
  - recurring - Filter recurring/one-time prices
  """
  @spec list(Plug.Conn.t()) :: Plug.Conn.t()
  def list(conn) do
    pagination_opts = parse_pagination_params(conn.params)

    Prices.list_namespace(PaperTiger.Connect.storage_namespace())
    |> ListFilters.apply(conn.params, [
      {:boolean, :active},
      {:created, :created},
      {:string, :currency},
      {:string_in, :lookup_keys, :lookup_key, max: 10},
      {:string, :product},
      {:nested_enum, [:recurring, :interval], ["day", "week", "month", "year"]},
      {:nested_string, [:recurring, :meter]},
      {:nested_enum, [:recurring, :usage_type], ["licensed", "metered"]},
      {:enum, :type, ["one_time", "recurring"]}
    ])
    |> case do
      {:ok, prices} ->
        result =
          prices
          |> PaperTiger.List.paginate(Map.put(pagination_opts, :url, "/v1/prices"))
          |> ListFilters.expand_page(conn.params)

        json_response(conn, 200, result)

      {:error, error} ->
        error_response(conn, error)
    end
  end

  defp build_price(params) do
    unit_amount =
      case Map.get(params, :unit_amount) do
        nil -> nil
        value -> to_integer(value)
      end

    recurring = build_recurring(Map.get(params, :recurring))

    %{
      active: to_boolean(Map.get(params, :active, true)),
      billing_scheme: Map.get(params, :billing_scheme, "per_unit"),
      created: PaperTiger.now(),
      currency: Map.get(params, :currency),
      custom_unit_amount: Map.get(params, :custom_unit_amount),
      id: generate_id("price", Map.get(params, :id)),
      livemode: false,
      lookup_key: Map.get(params, :lookup_key),
      metadata: Map.get(params, :metadata, %{}),
      nickname: Map.get(params, :nickname),
      object: "price",
      product: Map.get(params, :product),
      recurring: recurring,
      tax_behavior: Map.get(params, :tax_behavior, "unspecified"),
      tiers: Map.get(params, :tiers),
      tiers_mode: Map.get(params, :tiers_mode),
      transform_quantity: Map.get(params, :transform_quantity),
      type: if(Map.get(params, :recurring), do: "recurring", else: "one_time"),
      unit_amount: unit_amount,
      unit_amount_decimal: Map.get(params, :unit_amount_decimal)
    }
  end

  # Build recurring structure with defaults (matching Stripe API behavior)
  defp build_recurring(nil), do: nil

  defp build_recurring(%{} = recurring) do
    interval = Map.get(recurring, :interval) || Map.get(recurring, "interval")
    interval_count = Map.get(recurring, :interval_count) || Map.get(recurring, "interval_count")

    %{
      aggregate_usage: Map.get(recurring, :aggregate_usage) || Map.get(recurring, "aggregate_usage"),
      interval: interval,
      interval_count: if(interval_count, do: to_integer(interval_count), else: 1),
      meter: Map.get(recurring, :meter) || Map.get(recurring, "meter"),
      trial_period_days: get_recurring_integer(recurring, :trial_period_days),
      usage_type: Map.get(recurring, :usage_type) || Map.get(recurring, "usage_type") || "licensed"
    }
  end

  defp get_recurring_integer(recurring, key) do
    value = Map.get(recurring, key) || Map.get(recurring, Atom.to_string(key))

    if !is_nil(value) do
      to_integer(value)
    end
  end

  # Stripe automatically creates a Plan object for recurring prices (legacy API compatibility).
  # The Plan ID matches the Price ID. This enables code using the legacy Plans API to work
  # with prices created via the newer Prices API.
  defp maybe_create_plan_for_recurring_price(%{recurring: nil}), do: :ok

  defp maybe_create_plan_for_recurring_price(%{recurring: recurring} = price) when is_map(recurring) do
    plan = %{
      active: price.active,
      amount: price.unit_amount,
      amount_decimal: price.unit_amount_decimal,
      billing_scheme: price.billing_scheme || "per_unit",
      created: price.created,
      currency: price.currency,
      id: price.id,
      interval: Map.get(recurring, :interval),
      interval_count: Map.get(recurring, :interval_count) || 1,
      livemode: false,
      metadata: price.metadata || %{},
      nickname: price.nickname,
      object: "plan",
      product: price.product,
      usage_type: "licensed"
    }

    Plans.insert(plan)
    :ok
  end
end
