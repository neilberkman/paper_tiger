defmodule PaperTiger.Shapes do
  @moduledoc """
  The fields Stripe's current API versions carry on subscriptions, invoices
  and invoice line items, added alongside the ones PaperTiger has always
  returned.

  Stripe's `2025-03-31.basil` release moved several fields. A subscription's
  billing period went onto its items. An invoice's subscription went under
  `parent`. A line's price went under `pricing`. An SDK pinned to Basil or
  later reads the new places; an older one reads the old ones.

  PaperTiger does not serve one API version, so these objects carry both. The
  handlers keep reading and writing the fields they always have, which stay
  the source of truth, and the functions here derive the newer fields from
  them:

  | Object | Kept | Added |
  | --- | --- | --- |
  | Subscription | `current_period_start`, `current_period_end`, `discount` | `billing_mode`, `currency`, `discounts`, `invoice_settings`, the periods on each item |
  | Subscription item | `plan` | `current_period_start`, `current_period_end`, `discounts` |
  | Invoice | `subscription`, `payment_intent`, `charge`, `paid`, `tax` | `parent`, `discounts`, `issuer`, `payment_settings`, `total_taxes`, the customer snapshot, and the always-present amounts and counters |
  | Invoice line item | `price`, `proration`, `subscription_item`, `type` | `parent`, `pricing`, `taxes`, `discounts`, `subtotal` |

  `invoice/1` and `subscription/1` run on every write to their stores (see the
  `:shape` option of `PaperTiger.Store`), so events and expansions carry the
  same shape as responses. `subscription_item/2` and `line_item/1` run when
  those objects are read, because what they derive lives on another object
  that can change after they were written.

  Every function is idempotent, and none overrides a value a handler has
  already set for a field it only defaults.
  """

  alias PaperTiger.Store.Customers
  alias PaperTiger.Store.SubscriptionItems
  alias PaperTiger.Store.Subscriptions

  @invoice_defaults %{
    account_country: "US",
    account_name: nil,
    account_tax_ids: nil,
    amount_overpaid: 0,
    amount_paid_off_stripe: 0,
    amount_shipping: 0,
    application: nil,
    attempt_count: 0,
    attempted: false,
    auto_advance: false,
    automatic_tax: %{disabled_reason: nil, enabled: false, liability: nil, provider: nil, status: nil},
    automatically_finalizes_at: nil,
    billing_reason: "manual",
    collection_method: "charge_automatically",
    custom_fields: nil,
    customer_account: nil,
    customer_address: nil,
    customer_phone: nil,
    customer_shipping: nil,
    customer_tax_exempt: "none",
    customer_tax_ids: [],
    default_payment_method: nil,
    default_source: nil,
    default_tax_rates: [],
    description: nil,
    due_date: nil,
    effective_at: nil,
    ending_balance: nil,
    footer: nil,
    from_invoice: nil,
    hosted_invoice_url: nil,
    invoice_pdf: nil,
    issuer: %{type: "self"},
    last_finalization_error: nil,
    latest_revision: nil,
    livemode: false,
    next_payment_attempt: nil,
    on_behalf_of: nil,
    payment_settings: %{default_mandate: nil, payment_method_options: nil, payment_method_types: nil},
    post_payment_credit_notes_amount: 0,
    pre_payment_credit_notes_amount: 0,
    receipt_number: nil,
    rendering: nil,
    shipping_cost: nil,
    shipping_details: nil,
    starting_balance: 0,
    statement_descriptor: nil,
    status_transitions: %{finalized_at: nil, marked_uncollectible_at: nil, paid_at: nil, voided_at: nil},
    test_clock: nil,
    total_discount_amounts: [],
    total_pretax_credit_amounts: [],
    webhooks_delivered_at: nil
  }

  @subscription_defaults %{
    application: nil,
    application_fee_percent: nil,
    billing_cycle_anchor_config: nil,
    billing_mode: %{type: "classic"},
    billing_schedules: [],
    billing_thresholds: nil,
    cancellation_details: %{comment: nil, feedback: nil, reason: nil},
    currency: "usd",
    customer_account: nil,
    default_tax_rates: [],
    description: nil,
    invoice_settings: %{account_tax_ids: nil, issuer: %{type: "self"}},
    on_behalf_of: nil,
    pause_collection: nil,
    payment_settings: %{
      payment_method_options: nil,
      payment_method_types: nil,
      save_default_payment_method: "off"
    },
    pending_invoice_item_interval: nil,
    schedule: nil,
    test_clock: nil,
    transfer_data: nil,
    trial_settings: %{end_behavior: %{missing_payment_method: "create_invoice"}}
  }

  @line_item_defaults %{
    discount_amounts: [],
    discounts: [],
    livemode: false,
    metadata: %{},
    pretax_credit_amounts: [],
    taxes: []
  }

  @doc """
  Completes an invoice. Applied by the invoice store on every write.

  `parent`, `discounts`, `total_taxes` and the tax-exclusive totals are
  rederived each time, since the fields they come from (`subscription`,
  `total_discount_amounts`, `tax`, `subtotal`, `total`) can change. The
  customer's email and name are captured once, the first time the invoice is
  written, as Stripe snapshots them.
  """
  @spec invoice(map()) :: map()
  def invoice(invoice) when is_map(invoice) do
    @invoice_defaults
    |> Map.merge(invoice)
    |> put_lines_and_period()
    |> put_customer_snapshot()
    |> then(fn invoice ->
      tax = integer(invoice, :tax)

      Map.merge(invoice, %{
        discounts: discount_ids(Map.get(invoice, :total_discount_amounts)),
        parent: invoice_parent(invoice),
        subtotal_excluding_tax: Map.get(invoice, :subtotal),
        total_excluding_tax: excluding_tax(Map.get(invoice, :total), tax),
        total_taxes: total_taxes(tax, Map.get(invoice, :subtotal))
      })
    end)
  end

  @doc """
  Completes an invoice that is computed for a response and never stored (the
  upcoming and preview invoices), together with the lines it embeds.
  """
  @spec unstored_invoice(map()) :: map()
  def unstored_invoice(invoice) when is_map(invoice) do
    invoice
    |> invoice()
    |> Map.update(:lines, nil, fn
      %{data: lines} = list when is_list(lines) -> %{list | data: Enum.map(lines, &line_item/1)}
      other -> other
    end)
  end

  @doc """
  Completes a subscription. Applied by the subscription store on every write.

  `currency` is taken from the subscription's stored items. On the first
  write there are none yet, so it falls back to a value a handler set or to
  `usd`, and is corrected on the next write.

  `discounts` lists the id of the legacy `discount` when there is one. With
  no `discount`, entries a handler wrote there (a subscription schedule writes
  its phase's discounts) are kept, and ids left from an earlier `discount`
  are dropped.
  """
  @spec subscription(map()) :: map()
  def subscription(subscription) when is_map(subscription) do
    subscription = Map.merge(@subscription_defaults, subscription)

    Map.merge(subscription, %{
      currency: stored_items_currency(subscription) || subscription.currency || "usd",
      discounts: subscription_discounts(subscription)
    })
  end

  @doc """
  Attaches a subscription's items, each carrying the subscription's billing
  period, and takes the subscription's currency from them.
  """
  @spec with_items(map(), [map()]) :: map()
  def with_items(subscription, items) when is_map(subscription) and is_list(items) do
    items = Enum.map(items, &subscription_item(&1, subscription))

    subscription
    |> Map.put(:currency, items_currency(items) || Map.get(subscription, :currency) || "usd")
    |> Map.put(:items, %{
      data: items,
      has_more: false,
      object: "list",
      url: "/v1/subscription_items?subscription=#{subscription.id}"
    })
  end

  @doc """
  Completes a subscription item with the billing period of the subscription
  it belongs to. Without the subscription (`nil`) the item is returned with
  the defaults only.
  """
  @spec subscription_item(map(), map() | nil) :: map()
  def subscription_item(item, subscription) when is_map(item) do
    item
    |> Map.put_new(:billing_thresholds, nil)
    |> Map.put_new(:discounts, [])
    |> Map.put_new(:tax_rates, [])
    |> put_period(subscription)
  end

  @doc """
  Completes a subscription item read on its own, looking up its subscription.
  """
  @spec subscription_item(map()) :: map()
  def subscription_item(%{subscription: subscription_id} = item) when is_binary(subscription_id) do
    case Subscriptions.get(subscription_id) do
      {:ok, subscription} -> subscription_item(item, subscription)
      {:error, :not_found} -> subscription_item(item, nil)
    end
  end

  def subscription_item(item) when is_map(item), do: subscription_item(item, nil)

  @doc """
  Turns a stored invoice item into the line item an invoice lists.
  """
  @spec line_item(map()) :: map()
  def line_item(item) when is_map(item) do
    date = Map.get(item, :date) || Map.get(item, :created) || PaperTiger.now()

    @line_item_defaults
    |> Map.merge(item)
    |> Map.merge(%{
      object: "line_item",
      parent: line_parent(item),
      pricing: line_pricing(item),
      subtotal: integer(item, :amount)
    })
    # Stripe never discounts a proration.
    |> Map.put_new(:discountable, Map.get(item, :proration) != true)
    |> Map.put_new(:period, %{end: date, start: date})
    |> Map.put_new(:quantity_decimal, quantity_decimal(Map.get(item, :quantity)))
  end

  ## Invoice

  defp invoice_parent(%{subscription: subscription_id}) when is_binary(subscription_id) do
    %{
      quote_details: nil,
      subscription_details: %{metadata: subscription_metadata(subscription_id), subscription: subscription_id},
      type: "subscription_details"
    }
  end

  defp invoice_parent(_invoice), do: nil

  defp subscription_metadata(subscription_id) do
    case Subscriptions.get(subscription_id) do
      {:ok, subscription} -> Map.get(subscription, :metadata) || %{}
      {:error, :not_found} -> %{}
    end
  end

  # Every builder sets these three except the sparsest ones; an invoice with
  # no period is one for the moment it was created.
  defp put_lines_and_period(invoice) do
    at = Map.get(invoice, :created) || PaperTiger.now()

    invoice
    |> Map.put_new(:period_start, at)
    |> Map.put_new(:period_end, at)
    |> Map.put_new_lazy(:lines, fn ->
      %{data: [], has_more: false, object: "list", url: "/v1/invoices/#{Map.get(invoice, :id)}/lines"}
    end)
  end

  defp put_customer_snapshot(%{customer_email: _email, customer_name: _name} = invoice), do: invoice

  defp put_customer_snapshot(invoice) do
    customer =
      with customer_id when is_binary(customer_id) <- Map.get(invoice, :customer),
           {:ok, customer} <- Customers.get(customer_id) do
        customer
      else
        _no_customer -> %{}
      end

    invoice
    |> Map.put_new(:customer_email, Map.get(customer, :email))
    |> Map.put_new(:customer_name, Map.get(customer, :name))
  end

  defp total_taxes(tax, subtotal) when tax > 0 do
    [
      %{
        amount: tax,
        tax_behavior: "exclusive",
        tax_rate_details: nil,
        taxability_reason: "not_available",
        taxable_amount: subtotal,
        type: "tax_rate_details"
      }
    ]
  end

  defp total_taxes(_tax, _subtotal), do: []

  defp excluding_tax(total, tax) when is_integer(total), do: total - tax
  defp excluding_tax(total, _tax), do: total

  ## Subscription

  defp subscription_discounts(%{discount: %{id: id}}) when is_binary(id), do: [id]

  defp subscription_discounts(subscription) do
    subscription
    |> Map.get(:discounts)
    |> List.wrap()
    |> Enum.reject(&is_binary/1)
  end

  defp stored_items_currency(%{id: id}) when is_binary(id) do
    :subscription
    |> SubscriptionItems.find_by(id)
    |> Enum.sort_by(& &1.created, :asc)
    |> items_currency()
  end

  defp stored_items_currency(_subscription), do: nil

  defp put_period(item, %{current_period_end: period_end, current_period_start: period_start}) do
    Map.merge(item, %{current_period_end: period_end, current_period_start: period_start})
  end

  defp put_period(item, _no_subscription), do: item

  defp items_currency(items) do
    Enum.find_value(items, fn item ->
      case Map.get(item, :price) do
        %{currency: currency} when is_binary(currency) -> currency
        _no_price -> nil
      end
    end)
  end

  ## Line item

  defp line_parent(%{subscription_item: subscription_item} = item) when is_binary(subscription_item) do
    %{
      invoice_item_details: nil,
      subscription_item_details: %{
        invoice_item: nil,
        proration: Map.get(item, :proration) || false,
        proration_details: Map.get(item, :proration_details) || %{credited_items: nil},
        subscription: Map.get(item, :subscription),
        subscription_item: subscription_item
      },
      type: "subscription_item_details"
    }
  end

  defp line_parent(item) do
    %{
      invoice_item_details: %{
        invoice_item: Map.get(item, :id),
        proration: Map.get(item, :proration) || false,
        proration_details: Map.get(item, :proration_details) || %{credited_items: nil},
        subscription: Map.get(item, :subscription)
      },
      subscription_item_details: nil,
      type: "invoice_item_details"
    }
  end

  defp line_pricing(%{price: %{id: price_id} = price}) when is_binary(price_id) do
    %{
      price_details: %{price: price_id, product: product_id(Map.get(price, :product))},
      type: "price_details",
      unit_amount_decimal: decimal(Map.get(price, :unit_amount))
    }
  end

  defp line_pricing(_item), do: nil

  defp product_id(%{id: id}), do: id
  defp product_id(id), do: id

  defp quantity_decimal(quantity) when is_integer(quantity), do: Integer.to_string(quantity)
  defp quantity_decimal(_quantity), do: nil

  ## Shared

  # A discount is referenced by id from `discounts`, whether it came as a
  # `%{discount: id}` amount entry or as the discount object itself.
  defp discount_ids(discounts) when is_list(discounts) do
    discounts
    |> Enum.map(fn
      %{discount: id} when is_binary(id) -> id
      %{id: id} when is_binary(id) -> id
      _other -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp discount_ids(_none), do: []

  defp integer(map, key) do
    case Map.get(map, key) do
      value when is_integer(value) -> value
      _missing -> 0
    end
  end

  defp decimal(nil), do: nil
  defp decimal(amount), do: to_string(amount)
end
