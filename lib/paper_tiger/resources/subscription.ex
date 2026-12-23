defmodule PaperTiger.Resources.Subscription do
  @moduledoc """
  Handles Subscription resource endpoints.

  ## Endpoints

  - POST   /v1/subscriptions      - Create subscription
  - GET    /v1/subscriptions/:id  - Retrieve subscription
  - POST   /v1/subscriptions/:id  - Update subscription
  - DELETE /v1/subscriptions/:id  - Cancel subscription
  - GET    /v1/subscriptions      - List subscriptions

  ## Subscription Object

      %{
        id: "sub_...",
        object: "subscription",
        created: 1234567890,
        status: "active",
        customer: "cus_...",
        items: %{
          data: [%{id: "si_...", price: %{id: "price_...", object: "price", ...}, quantity: 1}]
        },
        current_period_start: 1234567890,
        current_period_end: 1237159890,
        # ... other fields
      }

  ## Subscription Statuses

  - active - Subscription is active
  - trialing - In trial period
  - past_due - Payment failed
  - canceled - Canceled
  - unpaid - Unpaid and canceled
  - incomplete - Incomplete (needs payment)
  - incomplete_expired - Incomplete and expired
  """

  import PaperTiger.Resource

  alias PaperTiger.AutomaticTax
  alias PaperTiger.Discounts
  alias PaperTiger.Proration
  alias PaperTiger.Resources.PaymentMethod
  alias PaperTiger.Resources.Price
  alias PaperTiger.Resources.Subscription.FirstInvoice
  alias PaperTiger.Search
  alias PaperTiger.Store.Customers
  alias PaperTiger.Store.InvoiceItems
  alias PaperTiger.Store.Invoices
  alias PaperTiger.Store.Prices
  alias PaperTiger.Store.SubscriptionItems
  alias PaperTiger.Store.Subscriptions

  @search_fields %{
    "canceled_at" => :numeric,
    "created" => :numeric,
    "metadata" => :token,
    "status" => :string
  }

  @doc """
  Creates a new subscription.

  ## Required Parameters

  - customer - Customer ID
  - items - Array of subscription items (each with quantity and either price
    or price_data, which defines the price in place of referencing one)

  ## Optional Parameters

  - id - Custom ID (must start with "sub_"). Useful for seeding deterministic data.
  - default_payment_method - Payment method ID
  - trial_period_days - Days of trial period
  - metadata - Key-value metadata
  - billing_cycle_anchor - Anchor for billing cycle
  - cancel_at_period_end - Cancel at end of current period
  """
  @spec create(Plug.Conn.t()) :: Plug.Conn.t()
  def create(conn) do
    with {:ok, _params} <- validate_params(conn.params, [:customer, :items]),
         customer_id = Map.get(conn.params, :customer),
         :ok <- validate_customer_exists(customer_id),
         :ok <- validate_default_payment_method(conn.params, customer_id),
         items = Map.get(conn.params, :items),
         :ok <- validate_inline_prices(items),
         :ok <- validate_prices_exist(items),
         # Built before the inline prices are inserted: a custom id without the
         # "sub_" prefix raises here, and must not leave a price behind.
         subscription = build_subscription(conn.params),
         {items, inline_prices} = insert_inline_prices(items),
         params = Map.put(conn.params, :items, items),
         {:ok, subscription} <- Subscriptions.insert(subscription),
         :ok <- create_subscription_items(subscription.id, items),
         first_invoice =
           FirstInvoice.plan(subscription, params, effective_payment_credential(subscription), Map.get(params, :status)),
         :ok <-
           first_invoice
           |> FirstInvoice.refusal(params)
           |> discard_subscription_on_error(subscription, inline_prices) do
      emit_inline_prices_created(inline_prices)
      first_invoice = FirstInvoice.store(first_invoice)

      {:ok, subscription} =
        subscription
        |> Map.merge(%{latest_invoice: first_invoice.invoice.id, status: first_invoice.subscription_status})
        |> Subscriptions.update()

      # The invoice is stored before this event, so the invoice the event
      # names exists, and settled after it, so the event comes ahead of the
      # invoice's own.
      subscription_with_items = load_subscription_items(subscription)
      :telemetry.execute([:paper_tiger, :subscription, :created], %{}, %{object: subscription_with_items})
      FirstInvoice.settle(first_invoice)

      subscription_with_items
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :invalid_params, field} ->
        missing_param_response(conn, field)

      {:error, :customer_not_found, customer_id} ->
        error_response(conn, PaperTiger.Error.not_found("customer", customer_id))

      {:error, %PaperTiger.Error{} = error} ->
        error_response(conn, error)

      {:error, :price_not_found, price_id, index} ->
        error = %PaperTiger.Error{
          code: "resource_missing",
          message: "No such price: '#{price_id}'",
          param: "items[#{index}][price]",
          status: 404,
          type: "invalid_request_error"
        }

        error_response(conn, error)
    end
  end

  @doc """
  Retrieves a subscription by ID.
  """
  @spec retrieve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def retrieve(conn, id) do
    case Subscriptions.get(id) do
      {:ok, subscription} ->
        subscription
        |> load_subscription_items()
        |> load_latest_invoice()
        |> maybe_expand(conn.params)
        |> then(&json_response(conn, 200, &1))

      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("subscription", id))
    end
  end

  @doc """
  Updates a subscription.

  ## Updatable Fields

  - items - Update subscription items
  - default_payment_method
  - trial_end
  - cancel_at_period_end
  - metadata
  - proration_behavior
  """
  @spec update(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def update(conn, id) do
    with {:ok, existing} <- Subscriptions.get(id),
         existing_items = SubscriptionItems.find_by(:subscription, id),
         :ok <- validate_inline_prices(Map.get(conn.params, :items)),
         # Everything that reads the other params runs before the inline prices
         # are inserted, so a malformed value cannot raise with a price in the
         # store. The item steps after it discard the prices when they refuse.
         # The items go to their own store. Merged into the record, the raw
         # request list replaced its items list object.
         coerced_params = conn.params |> Map.delete(:items) |> coerce_update_params(),
         updated = merge_updates(existing, coerced_params),
         updated = maybe_update_discount(updated, conn.params),
         updated = maybe_activate_subscription_after_trial(updated),
         {items, inline_prices} = insert_inline_prices(Map.get(conn.params, :items)),
         {:ok, item_operations} <-
           id
           |> prepare_subscription_item_updates(existing_items, items)
           |> discard_inline_prices_on_error(inline_prices),
         :ok <-
           id
           |> apply_subscription_item_operations(item_operations)
           |> discard_inline_prices_on_error(inline_prices),
         {:ok, updated} <- Subscriptions.update(updated) do
      emit_inline_prices_created(inline_prices)
      items_after_update = SubscriptionItems.find_by(:subscription, id)
      billable_items_changed = billable_items_changed?(existing_items, items_after_update)
      updated = maybe_create_proration_invoice(updated, conn.params, billable_items_changed, existing_items)

      updated_with_items = load_subscription_items(updated)
      previous_attributes = diff_attributes(existing, updated_with_items)
      items_changed = Map.has_key?(conn.params, :items)
      maybe_emit_subscription_updated_telemetry(previous_attributes, items_changed, updated_with_items)

      updated_with_items
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("subscription", id))

      {:error, %PaperTiger.Error{} = error} ->
        error_response(conn, error)
    end
  end

  @doc """
  Cancels a subscription.

  Note: DELETE /v1/subscriptions/:id cancels the subscription.
  For immediate cancellation, set cancel_at_period_end=false.
  """
  @spec delete(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def delete(conn, id) do
    with {:ok, subscription} <- Subscriptions.get(id),
         canceled = cancel_subscription(subscription),
         {:ok, canceled} <- Subscriptions.update(canceled) do
      canceled_with_items = load_subscription_items(canceled)
      :telemetry.execute([:paper_tiger, :subscription, :deleted], %{}, %{object: canceled_with_items})

      canceled_with_items
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("subscription", id))
    end
  end

  @doc """
  Lists all subscriptions with pagination.

  ## Parameters

  - limit - Number of items (default: 10, max: 100)
  - starting_after - Cursor for pagination
  - ending_before - Reverse cursor
  - customer - Filter by customer
  - status - Filter by status
  """
  @spec list(Plug.Conn.t()) :: Plug.Conn.t()
  def list(conn) do
    pagination_opts = parse_pagination_params(conn.params)

    filtered_subscriptions =
      PaperTiger.Connect.storage_namespace()
      |> Subscriptions.list_namespace()
      |> filter_by_status(Map.get(conn.params, :status))
      |> filter_by_customer(Map.get(conn.params, :customer))

    subscriptions_with_details =
      filtered_subscriptions
      |> Enum.map(&load_subscription_items/1)
      |> Enum.map(&load_latest_invoice/1)

    result =
      PaperTiger.List.paginate(
        subscriptions_with_details,
        Map.put(pagination_opts, :url, "/v1/subscriptions")
      )

    json_response(conn, 200, result)
  end

  # Stripe's status filter has two meta-values that are not literal statuses,
  # plus a documented default. Everything else matches the literal status.
  defp filter_by_status(subscriptions, nil) do
    Enum.reject(subscriptions, &(&1.status == "canceled"))
  end

  defp filter_by_status(subscriptions, status) when is_atom(status) do
    filter_by_status(subscriptions, Atom.to_string(status))
  end

  defp filter_by_status(subscriptions, "all"), do: subscriptions

  defp filter_by_status(subscriptions, "ended") do
    Enum.filter(subscriptions, &(&1.status in ["canceled", "incomplete_expired"]))
  end

  defp filter_by_status(subscriptions, status) do
    Enum.filter(subscriptions, &(&1.status == status))
  end

  defp filter_by_customer(subscriptions, nil), do: subscriptions

  defp filter_by_customer(subscriptions, customer_id) when is_binary(customer_id) do
    Enum.filter(subscriptions, &(&1.customer == customer_id))
  end

  @doc """
  Searches subscriptions with Stripe-style search query syntax.
  """
  @spec search(Plug.Conn.t()) :: Plug.Conn.t()
  def search(conn) do
    Subscriptions.list_namespace(PaperTiger.Connect.storage_namespace())
    |> Search.run(conn.params,
      fields: @search_fields,
      url: "/v1/subscriptions/search",
      decorate: fn subscription ->
        subscription
        |> load_subscription_items()
        |> load_latest_invoice()
        |> maybe_expand(conn.params)
      end
    )
    |> respond_to_search(conn)
  end

  @doc """
  Resumes a paused subscription.

  POST /v1/subscriptions/:id/resume

  Only a subscription whose status is `paused` can be resumed. It becomes
  `active`, and unless `billing_cycle_anchor` is `unchanged` a new billing
  period starts now, which is Stripe's default.

  Stripe issues an invoice for the new period and keeps the subscription
  paused until it is paid. That is not modelled: no invoice is issued here,
  `proration_behavior` and `proration_date` are ignored, and the subscription
  becomes active at once.
  """
  @spec resume(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def resume(conn, id) do
    case validate_resume_anchor(Map.get(conn.params, :billing_cycle_anchor)) do
      :ok -> resume_paused(conn, id)
      {:error, error} -> error_response(conn, error)
    end
  end

  defp validate_resume_anchor(anchor) when anchor in [nil, "now", "unchanged"], do: :ok

  defp validate_resume_anchor(_anchor) do
    error = PaperTiger.Error.invalid_request("Invalid billing_cycle_anchor: must be one of now or unchanged")
    {:error, %{error | param: "billing_cycle_anchor"}}
  end

  defp resume_paused(conn, id) do
    case Subscriptions.get(id) do
      {:ok, %{status: "paused"} = subscription} ->
        {:ok, resumed} = subscription |> resume_subscription(conn.params) |> Subscriptions.update()
        resumed_with_items = load_subscription_items(resumed)

        :telemetry.execute([:paper_tiger, :subscription, :resumed], %{}, %{object: resumed_with_items})

        :telemetry.execute(
          [:paper_tiger, :subscription, :updated],
          %{},
          telemetry_metadata(resumed_with_items, diff_attributes(subscription, resumed))
        )

        resumed_with_items
        |> maybe_expand(conn.params)
        |> then(&json_response(conn, 200, &1))

      {:ok, %{status: status}} ->
        error_response(
          conn,
          PaperTiger.Error.invalid_request(
            "Only a paused subscription can be resumed; this subscription's status is #{status}."
          )
        )

      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("subscription", id))
    end
  end

  defp resume_subscription(subscription, params) do
    resumed = Map.merge(subscription, %{pause_collection: nil, status: "active"})

    if Map.get(params, :billing_cycle_anchor) == "unchanged" do
      resumed
    else
      now = PaperTiger.now()
      length = subscription.current_period_end - subscription.current_period_start

      Map.merge(resumed, %{billing_cycle_anchor: now, current_period_end: now + length, current_period_start: now})
    end
  end

  @doc """
  Cancels a subscription immediately.

  POST /v1/subscriptions/:id/cancel

  Cancels the subscription right away without waiting for the current period to end.
  """
  @spec cancel(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def cancel(conn, id) do
    with {:ok, subscription} <- Subscriptions.get(id),
         canceled = cancel_subscription(subscription),
         {:ok, canceled} <- Subscriptions.update(canceled) do
      canceled
      |> load_subscription_items()
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("subscription", id))
    end
  end

  defp coerce_update_params(params) do
    params
    |> maybe_coerce_cancel_at_period_end()
    |> maybe_coerce_trial_end()
  end

  defp maybe_coerce_cancel_at_period_end(params) do
    case Map.get(params, :cancel_at_period_end) do
      nil -> params
      value -> Map.put(params, :cancel_at_period_end, to_boolean(value))
    end
  end

  defp maybe_coerce_trial_end(params) do
    case Map.get(params, :trial_end) do
      nil -> params
      :now -> Map.put(params, :trial_end, PaperTiger.now())
      "now" -> Map.put(params, :trial_end, PaperTiger.now())
      value when is_integer(value) -> params
      value when is_binary(value) -> Map.put(params, :trial_end, String.to_integer(value))
    end
  end

  defp maybe_activate_subscription_after_trial(subscription) do
    now = PaperTiger.now()
    trial_end = Map.get(subscription, :trial_end)
    status = Map.get(subscription, :status)

    if status == "trialing" && trial_end != nil && trial_end <= now do
      subscription
      |> Map.put(:status, "active")
      |> Map.put(:trial_end, nil)
      |> Map.put(:trial_start, nil)
      |> Map.put(:current_period_start, now)
      |> Map.put(:current_period_end, now + 30 * 86_400)
    else
      subscription
    end
  end

  defp get_item_field(item, field, default \\ nil) do
    Map.get(item, field) || Map.get(item, Atom.to_string(field), default)
  end

  defp calculate_trial_end(params, now) do
    case get_optional_integer(params, :trial_end) do
      nil ->
        trial_days = params |> Map.get(:trial_period_days, 0) |> to_integer()
        if trial_days > 0, do: now + trial_days * 86_400

      explicit_trial_end ->
        explicit_trial_end
    end
  end

  defp determine_subscription_status(params, trial_end) do
    case Map.get(params, :status) do
      nil -> derive_status_from_context(params, trial_end)
      explicit_status -> explicit_status
    end
  end

  defp derive_status_from_context(params, trial_end) do
    cond do
      trial_end -> "trialing"
      Map.get(params, :payment_behavior) == "default_incomplete" -> "incomplete"
      true -> "active"
    end
  end

  defp build_subscription(params) do
    now = PaperTiger.now()
    trial_end = calculate_trial_end(params, now)
    current_period_start = trial_end || now
    current_period_end = current_period_start + 30 * 86_400
    status = determine_subscription_status(params, trial_end)

    %{
      automatic_tax: AutomaticTax.automatic_tax(params, :subscription),
      billing_cycle_anchor: Map.get(params, :billing_cycle_anchor, current_period_start),
      cancel_at: nil,
      cancel_at_period_end: false,
      canceled_at: nil,
      collection_method: Map.get(params, :collection_method) || "charge_automatically",
      created: now,
      current_period_end: current_period_end,
      current_period_start: current_period_start,
      customer: Map.get(params, :customer),
      days_until_due: get_optional_integer(params, :days_until_due),
      default_payment_method: Map.get(params, :default_payment_method),
      default_source: Map.get(params, :default_source),
      discount: Discounts.build_from_params(params),
      ended_at: nil,
      id: generate_id("sub", Map.get(params, :id)),
      items: %{data: [], has_more: false, object: "list", url: "/v1/subscription_items"},
      latest_invoice: nil,
      livemode: false,
      metadata: Map.get(params, :metadata, %{}),
      next_pending_invoice_item_invoice: nil,
      object: "subscription",
      pending_setup_intent: nil,
      pending_update: nil,
      start_date: now,
      status: status,
      trial_end: trial_end,
      trial_start: if(trial_end, do: now)
    }
  end

  defp maybe_update_discount(subscription, params) do
    if Map.has_key?(params, :coupon) or Map.has_key?(params, :promotion_code) or Map.has_key?(params, :discounts) do
      Map.put(subscription, :discount, Discounts.build_from_params(params))
    else
      subscription
    end
  end

  defp create_subscription_items(subscription_id, items) when is_list(items) do
    now = PaperTiger.now()

    items
    |> Enum.with_index()
    |> Enum.each(fn {item, index} ->
      subscription_item = build_subscription_item(subscription_id, item, now + index, nil)
      SubscriptionItems.insert(subscription_item)
    end)

    :ok
  end

  defp create_subscription_items(_subscription_id, _items), do: :ok

  # Stripe accepts both price IDs and plan IDs here; prices are validated
  # upfront in validate_prices_exist/1, so this normally succeeds.
  defp fetch_price_object(price_id) when is_binary(price_id) do
    case Prices.get_or_plan(price_id) do
      {:ok, price} -> price
      {:error, :not_found} -> nil
    end
  end

  defp fetch_price_object(_), do: nil

  # Validates that the customer exists in the store
  defp validate_customer_exists(customer_id) do
    case Customers.get(customer_id) do
      {:ok, _customer} -> :ok
      {:error, :not_found} -> {:error, :customer_not_found, customer_id}
    end
  end

  # Stripe refuses a default_payment_method that does not exist or that is
  # attached to another customer. One attached to nobody is let through, so
  # `pm_card_visa` can be named without an attach call first.
  defp validate_default_payment_method(params, customer_id) do
    case Map.get(params, :default_payment_method) do
      id when is_binary(id) and id != "" ->
        case PaymentMethod.fetch(id) do
          {:ok, %{customer: owner}} when owner in [nil, customer_id] ->
            :ok

          {:ok, _attached_elsewhere} ->
            error =
              PaperTiger.Error.invalid_request(
                "The customer does not have a payment method with the ID #{id}. " <>
                  "The payment method must be attached to the customer."
              )

            {:error, %{error | code: "resource_missing", param: "default_payment_method"}}

          {:error, :not_found} ->
            {:error, %{PaperTiger.Error.not_found("payment_method", id) | param: "default_payment_method"}}
        end

      _not_given ->
        :ok
    end
  end

  # Validates that all prices in the items list exist in the store
  # Note: Stripe accepts both plan IDs and price IDs for the :price key
  defp validate_prices_exist(items) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {item, index}, :ok ->
      price_id = get_item_field(item, :price)

      cond do
        # Checked by validate_inline_prices/1; the price does not exist yet.
        inline_price_data(item) ->
          {:cont, :ok}

        not is_binary(price_id) ->
          error = PaperTiger.Error.invalid_request("Missing required parameter", "items[#{index}][price]")
          {:halt, {:error, error}}

        # Try to find as price first, then as plan (Stripe API accepts both)
        validate_price_or_plan_exists(price_id) == :ok ->
          {:cont, :ok}

        true ->
          {:halt, {:error, :price_not_found, price_id, index}}
      end
    end)
  end

  defp validate_prices_exist(_), do: :ok

  # `items[][price_data]` defines a price in place of referencing one. The
  # blocks are checked up front; each is later replaced by the id of a Price
  # created from it, so every step after that sees an ordinary `price`.
  defp validate_inline_prices(items) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {item, index} ->
      with %{} = price_data <- inline_price_data(item),
           {:error, _error} = invalid <- Price.validate_inline(price_data, "items[#{index}][price_data]") do
        invalid
      else
        _valid_or_absent -> nil
      end
    end)
  end

  defp validate_inline_prices(_items), do: :ok

  defp insert_inline_prices(items) when is_list(items) do
    Enum.map_reduce(items, [], fn item, inserted ->
      case inline_price_data(item) do
        nil ->
          {item, inserted}

        price_data ->
          price = Price.insert_inline(price_data)
          {item |> Map.drop([:price_data, "price_data"]) |> Map.put(:price, price.id), [price | inserted]}
      end
    end)
  end

  defp insert_inline_prices(items), do: {items, []}

  # A `price` on the same item takes precedence over `price_data`.
  defp inline_price_data(item) when is_map(item) do
    with nil <- get_item_field(item, :price),
         %{} = price_data <- get_item_field(item, :price_data) do
      price_data
    else
      _price_or_no_data -> nil
    end
  end

  defp inline_price_data(_item), do: nil

  defp emit_inline_prices_created(inline_prices) do
    inline_prices
    |> Enum.reverse()
    |> Enum.each(&:telemetry.execute([:paper_tiger, :price, :created], %{}, %{object: &1}))
  end

  defp discard_inline_prices_on_error({:error, _error} = refused, inline_prices) do
    Enum.each(inline_prices, &Price.discard_inline/1)
    refused
  end

  defp discard_inline_prices_on_error(prepared, _inline_prices), do: prepared

  # `payment_behavior: error_if_incomplete` refuses the request once the
  # subscription and its items are already stored, so they are removed again.
  defp discard_subscription_on_error({:error, _error} = refused, subscription, inline_prices) do
    :subscription
    |> SubscriptionItems.find_by(subscription.id)
    |> Enum.each(&SubscriptionItems.delete(&1.id))

    :ok = Subscriptions.delete(subscription.id)
    Enum.each(inline_prices, &Price.discard_inline/1)
    refused
  end

  defp discard_subscription_on_error(:ok, _subscription, _inline_prices), do: :ok

  # Stripe accepts both price IDs and plan IDs
  defp validate_price_or_plan_exists(id) do
    with {:ok, _price} <- Prices.get_or_plan(id), do: :ok
  end

  defp diff_attributes(old, new) do
    tracked_fields = [
      :status,
      :cancel_at,
      :cancel_at_period_end,
      :metadata,
      :default_payment_method,
      :coupon,
      :discount
    ]

    Enum.reduce(tracked_fields, %{}, fn field, acc ->
      old_val = Map.get(old, field)
      new_val = Map.get(new, field)

      if old_val == new_val, do: acc, else: Map.put(acc, field, old_val)
    end)
  end

  defp load_subscription_items(subscription) do
    items =
      SubscriptionItems.find_by(:subscription, subscription.id)
      |> Enum.sort_by(& &1.created, :asc)

    PaperTiger.Shapes.with_items(subscription, items)
  end

  # Stripe treats update items as deltas: an id updates or deletes the named
  # item, an id-less entry adds an item, and unmentioned items remain unchanged.
  # Prepare every operation before writing so one invalid item rejects the
  # entire request without partially mutating the subscription or its items.
  defp prepare_subscription_item_updates(subscription_id, existing_items, items) when is_list(items) do
    existing_by_id = Map.new(existing_items, &{&1.id, &1})
    now = PaperTiger.now()

    with :ok <- validate_unique_subscription_item_ids(items) do
      items
      |> Enum.with_index()
      |> Enum.reduce_while(
        {:ok, []},
        &accumulate_subscription_item_operation(&1, &2, subscription_id, existing_by_id, now)
      )
      |> reverse_prepared_operations()
    end
  end

  defp prepare_subscription_item_updates(_subscription_id, _existing_items, _items), do: {:ok, []}

  defp accumulate_subscription_item_operation({item, index}, {:ok, operations}, subscription_id, existing_by_id, now) do
    case prepare_subscription_item_operation(subscription_id, existing_by_id, item, index, now) do
      {:ok, operation} -> {:cont, {:ok, [operation | operations]}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp validate_unique_subscription_item_ids(items) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while(MapSet.new(), fn {item, index}, seen_ids ->
      item_id = get_item_field(item, :id)

      if item_id && MapSet.member?(seen_ids, item_id) do
        error =
          PaperTiger.Error.invalid_request(
            "Cannot update the same subscription item more than once",
            "items[#{index}][id]"
          )

        {:halt, {:error, error}}
      else
        {:cont, if(item_id, do: MapSet.put(seen_ids, item_id), else: seen_ids)}
      end
    end)
    |> case do
      %MapSet{} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp prepare_subscription_item_operation(subscription_id, existing_by_id, item, index, now) do
    case get_item_field(item, :id) do
      nil -> prepare_new_subscription_item(subscription_id, item, index, now)
      item_id -> prepare_existing_subscription_item(existing_by_id, item_id, item, index)
    end
  end

  defp prepare_existing_subscription_item(existing_by_id, item_id, item, index) do
    case Map.fetch(existing_by_id, item_id) do
      {:ok, existing} -> prepare_existing_subscription_item(existing, item, index)
      :error -> {:error, invalid_subscription_item_error(item_id, index)}
    end
  end

  defp prepare_existing_subscription_item(existing, item, index) do
    if item_deleted?(item) do
      {:ok, {:delete, existing.id}}
    else
      with :ok <- validate_optional_subscription_item_price(item, index) do
        {:ok, {:update, update_existing_item(existing, item)}}
      end
    end
  end

  defp prepare_new_subscription_item(subscription_id, item, index, now) do
    if item_deleted?(item) do
      {:error, PaperTiger.Error.invalid_request("Missing required parameter", "items[#{index}][id]")}
    else
      with :ok <- validate_required_subscription_item_price(item, index) do
        {:ok, {:insert, build_subscription_item(subscription_id, item, now + index, nil)}}
      end
    end
  end

  defp validate_optional_subscription_item_price(item, index) do
    case get_item_field(item, :price) do
      nil -> :ok
      price_id -> validate_subscription_item_price(price_id, index)
    end
  end

  defp validate_required_subscription_item_price(item, index) do
    case get_item_field(item, :price) do
      nil -> {:error, PaperTiger.Error.invalid_request("Missing required parameter", "items[#{index}][price]")}
      price_id -> validate_subscription_item_price(price_id, index)
    end
  end

  defp validate_subscription_item_price(price_id, index) do
    case validate_price_or_plan_exists(price_id) do
      :ok -> :ok
      {:error, :not_found} -> {:error, subscription_item_price_not_found_error(price_id, index)}
    end
  end

  defp invalid_subscription_item_error(item_id, index) do
    PaperTiger.Error.invalid_request(
      "Subscription item '#{item_id}' does not belong to this subscription",
      "items[#{index}][id]"
    )
  end

  defp subscription_item_price_not_found_error(price_id, index) do
    %PaperTiger.Error{
      code: "resource_missing",
      message: "No such price: '#{price_id}'",
      param: "items[#{index}][price]",
      status: 404,
      type: "invalid_request_error"
    }
  end

  defp reverse_prepared_operations({:ok, operations}), do: {:ok, Enum.reverse(operations)}
  defp reverse_prepared_operations(error), do: error

  defp apply_subscription_item_operations(subscription_id, operations) do
    case SubscriptionItems.mutate_owned(:subscription, subscription_id, operations) do
      :ok ->
        :ok

      {:error, {_reason, item_id}} ->
        {:error,
         PaperTiger.Error.invalid_request(
           "Subscription item '#{item_id}' changed while the request was being processed",
           "items"
         )}
    end
  end

  # Form-encoded bodies carry booleans as strings, so accept both forms.
  defp item_deleted?(item), do: get_item_field(item, :deleted) in [true, "true"]

  defp build_subscription_item(subscription_id, item, created_at, custom_id) do
    price_id = get_item_field(item, :price)
    price_object = fetch_price_object(price_id)

    # Build plan object from price for backwards compatibility (Stripe API populates both)
    plan_object = build_plan_from_price(price_object)

    %{
      created: created_at,
      id: custom_id || generate_id("si"),
      metadata: get_item_field(item, :metadata, %{}),
      object: "subscription_item",
      plan: plan_object,
      price: price_object,
      quantity: item |> get_item_field(:quantity, 1) |> to_integer(),
      subscription: subscription_id
    }
  end

  # Builds a plan object from a price for backwards compatibility
  # The real Stripe API populates both plan and price on subscription items
  defp build_plan_from_price(nil), do: nil

  defp build_plan_from_price(price) do
    %{
      active: price.active,
      amount: price.unit_amount,
      created: price.created,
      currency: price.currency,
      id: price.id,
      interval: get_in(price, [:recurring, :interval]),
      interval_count: get_in(price, [:recurring, :interval_count]) || 1,
      livemode: price.livemode,
      metadata: price.metadata,
      nickname: price.nickname,
      object: "plan",
      product: price.product
    }
  end

  defp update_existing_item(existing, updates) do
    price_id = get_item_field(updates, :price)
    new_price = if(price_id, do: fetch_price_object(price_id), else: existing.price)
    new_plan = if(price_id, do: build_plan_from_price(new_price), else: existing[:plan])

    existing
    |> Map.put(:metadata, get_item_field(updates, :metadata, existing.metadata))
    |> Map.put(:price, new_price)
    |> Map.put(:plan, new_plan)
    |> Map.put(:quantity, updates |> get_item_field(:quantity, existing.quantity) |> to_integer())
  end

  defp cancel_subscription(subscription) do
    now = PaperTiger.now()

    # Stripe returns "incomplete_expired" when cancelling incomplete subscriptions
    new_status =
      if subscription.status == "incomplete" do
        "incomplete_expired"
      else
        "canceled"
      end

    %{
      subscription
      | canceled_at: now,
        ended_at: now,
        status: new_status
    }
  end

  # When proration_behavior is set and items changed, Stripe creates a proration
  # invoice and sets latest_invoice on the subscription response.
  defp maybe_create_proration_invoice(subscription, params, billable_items_changed?, pre_update_items) do
    proration_behavior = Map.get(params, :proration_behavior)

    if should_create_proration_invoice?(billable_items_changed?, proration_behavior),
      do: create_proration_invoice(subscription, params, pre_update_items),
      else: subscription
  end

  defp should_create_proration_invoice?(billable_items_changed?, proration_behavior) do
    billable_items_changed? and proration_behavior in ["always_invoice", "create_prorations"]
  end

  # The lines come from PaperTiger.Proration — the same arithmetic the
  # create_preview quote uses — so what was quoted is what is charged: credit
  # the removed items' unused remainder, charge the added items' remainder,
  # scaled by how much of the current period is left. A net credit clamps the
  # charge to zero rather than inventing a negative payment.
  defp create_proration_invoice(subscription, params, pre_update_items) do
    proration_behavior = Map.get(params, :proration_behavior)
    items = SubscriptionItems.find_by(:subscription, subscription.id)
    now = PaperTiger.now()
    invoice_id = generate_id("in")
    ratio = Proration.remaining_ratio(subscription, now)

    lines =
      Proration.lines(
        Enum.map(pre_update_items, &normalize_proration_item/1),
        Enum.map(items, &normalize_proration_item/1),
        ratio,
        now
      )
      |> Enum.map(&attach_proration_line_context(&1, subscription, invoice_id))

    total = Enum.reduce(lines, 0, fn line, acc -> acc + line.amount end)
    amount_due = max(total, 0)
    payment_credential = effective_payment_credential(subscription)
    auto_paid = proration_auto_paid?(subscription, payment_credential, proration_behavior, amount_due)
    status = proration_invoice_status(proration_behavior, auto_paid)
    subscription = maybe_mark_proration_payment_failed(subscription, params, auto_paid)

    invoice =
      build_proration_invoice_payload(
        subscription,
        invoice_id,
        lines,
        now,
        total,
        amount_due,
        auto_paid,
        status
      )

    Enum.each(lines, &InvoiceItems.insert/1)
    {:ok, _} = Invoices.insert(invoice)
    persist_latest_invoice(subscription, invoice_id)
  end

  # Store items embed the full price object; direct maps may carry a bare id.
  defp normalize_proration_item(item) do
    price = item[:price]
    price_map = if is_map(price), do: price, else: %{}
    price_id = price_map[:id] || price_map["id"] || (is_binary(price) && price) || nil

    %{
      price_id: price_id,
      product: price_map[:product],
      quantity: item[:quantity] || 1,
      unit_amount: price_map[:unit_amount] || 0
    }
  end

  defp attach_proration_line_context(line, subscription, invoice_id) do
    Map.merge(line, %{
      customer: subscription.customer,
      invoice: invoice_id,
      subscription: subscription.id
    })
  end

  defp proration_auto_paid?(_subscription, _payment_credential, "always_invoice", 0), do: true

  defp proration_auto_paid?(subscription, payment_credential, proration_behavior, _amount_due) do
    proration_behavior == "always_invoice" and
      Map.get(subscription, :collection_method, "charge_automatically") == "charge_automatically" and
      not is_nil(payment_credential)
  end

  defp proration_invoice_status("always_invoice", true), do: "paid"
  defp proration_invoice_status("always_invoice", false), do: "open"
  defp proration_invoice_status(_, _), do: "draft"

  defp maybe_mark_proration_payment_failed(subscription, params, false) do
    payment_behavior = Map.get(params, :payment_behavior, "allow_incomplete")

    if Map.get(subscription, :collection_method, "charge_automatically") == "charge_automatically" and
         Map.get(params, :proration_behavior) == "always_invoice" and
         payment_behavior in ["allow_incomplete", "default_incomplete"] do
      Map.put(subscription, :status, "past_due")
    else
      subscription
    end
  end

  defp maybe_mark_proration_payment_failed(subscription, _params, _auto_paid), do: subscription

  defp build_proration_invoice_payload(subscription, invoice_id, lines, now, total, amount_due, auto_paid, status) do
    %{
      amount_due: amount_due,
      amount_paid: if(auto_paid, do: amount_due, else: 0),
      amount_remaining: if(auto_paid, do: 0, else: amount_due),
      created: now,
      currency: Proration.invoice_currency(lines),
      customer: subscription.customer,
      id: invoice_id,
      lines: %{data: lines, has_more: false, object: "list", url: "/v1/invoices/#{invoice_id}/lines"},
      livemode: false,
      metadata: %{},
      # A draft has no number until it is finalized.
      number: if(status != "draft", do: generate_id("inv")),
      object: "invoice",
      paid: auto_paid,
      period_end: now + 30 * 86_400,
      period_start: now,
      status: status,
      status_transitions: %{
        finalized_at: if(status in ["open", "paid"], do: now),
        marked_uncollectible_at: nil,
        paid_at: if(auto_paid, do: now),
        voided_at: nil
      },
      subscription: subscription.id,
      subtotal: total,
      total: total
    }
  end

  defp persist_latest_invoice(subscription, invoice_id) do
    updated = Map.put(subscription, :latest_invoice, invoice_id)
    {:ok, _} = Subscriptions.update(updated)
    updated
  end

  # Stripe resolves automatic invoice payment in this order: subscription
  # payment method/source, then customer invoice settings/default source.
  defp effective_payment_credential(subscription) do
    subscription_credentials = [
      {:payment_method, Map.get(subscription, :default_payment_method)},
      {:source, Map.get(subscription, :default_source)}
    ]

    Enum.find(
      subscription_credentials ++ customer_payment_credentials(subscription.customer),
      &valid_payment_credential?/1
    )
  end

  defp customer_payment_credentials(customer_id) do
    case Customers.get(customer_id) do
      {:ok, customer} ->
        invoice_settings = Map.get(customer, :invoice_settings) || %{}

        [
          {:payment_method, payment_field(invoice_settings, :default_payment_method)},
          {:payment_method, payment_field(customer, :default_payment_method)},
          {:source, payment_field(customer, :default_source)}
        ]

      {:error, :not_found} ->
        []
    end
  end

  defp payment_field(map, field), do: Map.get(map, field) || Map.get(map, Atom.to_string(field))

  defp valid_payment_credential?({_type, id}), do: is_binary(id) and id != ""

  # Only emit telemetry when something actually changed, matching Stripe's
  # behavior. Without this, no-op metadata updates create an infinite
  # webhook delivery cascade.
  defp maybe_emit_subscription_updated_telemetry(previous_attributes, items_changed, updated_with_items) do
    if previous_attributes != %{} or items_changed do
      telemetry_metadata = telemetry_metadata(updated_with_items, previous_attributes)
      :telemetry.execute([:paper_tiger, :subscription, :updated], %{}, telemetry_metadata)
    end
  end

  defp telemetry_metadata(updated_with_items, previous_attributes) do
    base = %{object: updated_with_items}

    if previous_attributes == %{},
      do: base,
      else: Map.put(base, :previous_attributes, previous_attributes)
  end

  defp billable_items_changed?(old_items, new_items) do
    billable_item_signature(old_items) != billable_item_signature(new_items)
  end

  defp billable_item_signature(items) do
    Enum.reduce(items, %{}, fn item, acc ->
      price = item[:price] || item["price"]
      price_id = if is_map(price), do: price[:id] || price["id"], else: price
      quantity = item[:quantity] || item["quantity"] || 1
      quantity = if is_integer(quantity), do: quantity, else: to_integer(quantity)

      if is_nil(price_id) do
        acc
      else
        Map.update(acc, to_string(price_id), quantity, &(&1 + quantity))
      end
    end)
  end

  # Loads the latest invoice ID for this subscription from the store
  # Note: By default Stripe returns only the invoice ID, not the full object
  # The full object is returned only when expand: ["latest_invoice"] is passed
  defp load_latest_invoice(subscription) do
    latest_invoice_id =
      Invoices.find_by(:subscription, subscription.id)
      |> Enum.sort_by(& &1.created, :desc)
      |> List.first()
      |> case do
        nil -> nil
        invoice -> invoice.id
      end

    Map.put(subscription, :latest_invoice, latest_invoice_id)
  end
end
