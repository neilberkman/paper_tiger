defmodule PaperTiger.Resources.Subscription.FirstInvoice do
  @moduledoc """
  The invoice Stripe issues when a subscription is created.

  Every new subscription gets one. What it looks like, and the status the
  subscription starts in, follow from what there is to collect and how:

  | Situation | Invoice | PaymentIntent | Subscription |
  | --- | --- | --- | --- |
  | In a trial, or nothing to pay | paid, for 0 | none | `trialing` / `active` |
  | `collection_method: send_invoice` | open | none | `active` |
  | A payment method or source to charge | paid | succeeded, with a Charge | `active` |
  | A decline test card to charge | open | requires_payment_method, failed Charge | `incomplete` |
  | Nothing to charge | open | requires_payment_method | `incomplete` |

  With `payment_behavior: error_if_incomplete` the last two rows refuse the
  request instead, and no subscription is created.

  A credential counts as something to charge only if it exists and is not
  attached to a different customer. One that fails that test is treated as
  nothing to charge.

  ## The `status` parameter

  `status` on subscription create is a PaperTiger extension for seeding a
  subscription in a given state. It sets the subscription's status whatever
  the invoice turns out to be. The first three rows above are decided before
  it is looked at: a trial or an amount of 0 is paid for 0, and
  `send_invoice` is open. Past those, where there is an amount to collect by
  charging, the invoice is shaped to agree with the status: a status that
  means payment is owed (`incomplete`, `incomplete_expired`, `past_due`,
  `unpaid`) gets an open invoice, and any other status gets a paid one,
  charged to the credential when it can be and marked paid out of band when
  it cannot.

  ## Three steps

  `plan/4` decides and writes nothing. `store/1` writes the invoice, its
  lines and its PaymentIntent, all as they stand before any payment, and
  emits nothing. `settle/1` emits the events in the order Stripe does, takes
  the payment, and updates the objects as it goes, so each event carries its
  object as it was at that point.

  The caller emits `customer.subscription.created` between `store/1` and
  `settle/1`: by then the invoice it names exists, and the event comes before
  the invoice's own.
  """

  import PaperTiger.Resource, only: [generate_id: 1]

  alias PaperTiger.AutomaticTax
  alias PaperTiger.ChargeHelper
  alias PaperTiger.Discounts
  alias PaperTiger.Proration
  alias PaperTiger.Resources.PaymentMethod
  alias PaperTiger.Store.BankAccounts
  alias PaperTiger.Store.Cards
  alias PaperTiger.Store.InvoiceItems
  alias PaperTiger.Store.Invoices
  alias PaperTiger.Store.PaymentIntents
  alias PaperTiger.Store.Sources
  alias PaperTiger.Store.SubscriptionItems

  @payment_owed_statuses ~w(incomplete incomplete_expired past_due unpaid)
  @default_days_until_due 30

  @typedoc """
  How the first invoice is settled.

  - `:nothing_to_pay` - paid for 0, no payment
  - `:sent` - open, to be paid by the customer later
  - `:charged` - paid by charging the credential
  - `:paid_out_of_band` - paid with no payment recorded (seeded status only)
  - `:awaiting_payment` - open, nothing to charge
  - `{:declined, payment_method, decline_code}` - open, the charge failed
  """
  @type outcome ::
          :nothing_to_pay
          | :sent
          | :charged
          | :paid_out_of_band
          | :awaiting_payment
          | {:declined, map(), String.t()}

  @type credential :: {:payment_method | :source, String.t()} | nil

  @type plan :: %{
          optional(:payment_intent) => map() | nil,
          required(:credential) => credential(),
          required(:invoice) => map(),
          required(:lines) => [map()],
          required(:outcome) => outcome(),
          required(:subscription_status) => String.t()
        }

  @doc """
  Decides the first invoice for a subscription whose items are already in the
  store. Nothing is written.

  `credential` is the payment method or source the subscription would charge,
  or `nil`.
  """
  @spec plan(map(), map(), credential(), String.t() | nil) :: plan()
  def plan(subscription, params, credential, explicit_status) do
    credential = chargeable(credential, subscription.customer)
    invoice_id = generate_id("in")
    trial? = not is_nil(Map.get(subscription, :trial_end))
    lines = build_lines(subscription, invoice_id, trial?)
    {lines, amounts} = amounts(lines, subscription, params)

    outcome = outcome(subscription, amounts.total, credential, explicit_status, trial?)

    %{
      credential: credential,
      invoice: build_invoice(invoice_id, subscription, params, amounts, outcome),
      lines: lines,
      outcome: outcome,
      subscription_status: explicit_status || subscription_status(outcome, trial?)
    }
  end

  @doc """
  The error Stripe returns for `payment_behavior: error_if_incomplete` when
  the first invoice cannot be paid, or `:ok` when the plan can go ahead.
  """
  @spec refusal(plan(), map()) :: :ok | {:error, PaperTiger.Error.t()}
  def refusal(%{outcome: outcome}, params) do
    case {Map.get(params, :payment_behavior), outcome} do
      {"error_if_incomplete", :awaiting_payment} ->
        error =
          PaperTiger.Error.invalid_request(
            "This customer has no attached payment source or default payment method. " <>
              "Please consider adding a default payment method."
          )

        {:error, %{error | code: "resource_missing"}}

      {"error_if_incomplete", {:declined, _payment_method, decline_code}} ->
        {:error, PaperTiger.Error.card_declined(code: decline_code)}

      _payable_or_allowed_incomplete ->
        :ok
    end
  end

  @doc """
  Writes the planned invoice, its lines and, when the outcome involves a
  payment, its PaymentIntent. Everything is stored as it stands before any
  payment is taken, and no event is emitted. Returns the plan with the stored
  invoice and PaymentIntent.
  """
  @spec store(plan()) :: plan()
  def store(%{invoice: invoice, lines: lines} = plan) do
    Enum.each(lines, &InvoiceItems.insert/1)
    payment_intent = insert_payment_intent(plan)

    {:ok, invoice} =
      invoice
      |> Map.put(:payment_intent, payment_intent && payment_intent.id)
      |> Invoices.insert()

    Map.merge(plan, %{invoice: invoice, payment_intent: payment_intent})
  end

  @doc """
  Emits the stored invoice's events, takes whatever payment the outcome calls
  for, and updates the invoice, PaymentIntent and Charge to match. Returns
  the invoice as it ends up.
  """
  @spec settle(plan()) :: map()
  def settle(%{invoice: invoice, payment_intent: payment_intent} = plan) do
    :telemetry.execute([:paper_tiger, :invoice, :created], %{}, %{object: invoice})
    :telemetry.execute([:paper_tiger, :invoice, :finalized], %{}, %{object: invoice})

    if payment_intent do
      :telemetry.execute([:paper_tiger, :payment_intent, :created], %{}, %{object: payment_intent})
    end

    settle_outcome(plan)
  end

  ## Deciding

  defp outcome(_subscription, _total, _credential, _explicit_status, true = _trial?), do: :nothing_to_pay
  defp outcome(_subscription, total, _credential, _explicit_status, _trial?) when total <= 0, do: :nothing_to_pay
  defp outcome(%{collection_method: "send_invoice"}, _total, _credential, _explicit_status, _trial?), do: :sent

  defp outcome(_subscription, _total, _credential, explicit_status, _trial?)
       when explicit_status in @payment_owed_statuses do
    :awaiting_payment
  end

  defp outcome(_subscription, _total, credential, explicit_status, _trial?) do
    case {declining_payment_method(credential), credential, explicit_status} do
      {{payment_method, decline_code}, _credential, nil} -> {:declined, payment_method, decline_code}
      {nil, nil, nil} -> :awaiting_payment
      {nil, nil, _seeded_status} -> :paid_out_of_band
      {nil, _credential, _any_status} -> :charged
      {_declining, _credential, _seeded_status} -> :paid_out_of_band
    end
  end

  defp subscription_status(:awaiting_payment, _trial?), do: "incomplete"
  defp subscription_status({:declined, _payment_method, _decline_code}, _trial?), do: "incomplete"
  defp subscription_status(_settled, true = _trial?), do: "trialing"
  defp subscription_status(_settled, _trial?), do: "active"

  # The payment method behind the credential, when it is one of Stripe's
  # decline test cards. A test card that has never been used is not in the
  # store yet, so the test set is loaded on demand.
  defp declining_payment_method({:payment_method, id}) do
    with {:ok, payment_method} <- PaymentMethod.fetch(id),
         decline_code when is_binary(decline_code) <-
           payment_method |> Map.get(:metadata, %{}) |> Map.get(:_paper_tiger_decline_code) do
      {payment_method, decline_code}
    else
      _not_declining -> nil
    end
  end

  defp declining_payment_method(_source_or_nil), do: nil

  # A credential is charged only if it exists and is not another customer's.
  # Anything else is nothing to charge, where it used to be a fabricated
  # successful payment.
  defp chargeable({:payment_method, id} = credential, customer_id) do
    case PaymentMethod.fetch(id) do
      {:ok, payment_method} -> if(owned_by?(payment_method, customer_id), do: credential)
      {:error, :not_found} -> nil
    end
  end

  defp chargeable({:source, id} = credential, customer_id) do
    [Cards, BankAccounts, Sources]
    |> Enum.find_value(fn store ->
      case store.get(id) do
        {:ok, source} -> source
        {:error, :not_found} -> nil
      end
    end)
    |> case do
      nil -> nil
      source -> if(owned_by?(source, customer_id), do: credential)
    end
  end

  defp chargeable(nil, _customer_id), do: nil

  defp owned_by?(object, customer_id), do: Map.get(object, :customer) in [nil, customer_id]

  ## Building

  defp build_lines(subscription, invoice_id, trial?) do
    now = PaperTiger.now()

    :subscription
    |> SubscriptionItems.find_by(subscription.id)
    |> Enum.sort_by(& &1.created, :asc)
    |> Enum.map(fn item ->
      price = item[:price] || %{}
      unit_amount = if(trial?, do: 0, else: price[:unit_amount] || 0)
      quantity = item[:quantity] || 1

      %{
        amount: unit_amount * quantity,
        currency: price[:currency] || "usd",
        customer: subscription.customer,
        date: now,
        description: line_description(price, trial?),
        id: generate_id("ii"),
        invoice: invoice_id,
        livemode: false,
        metadata: %{},
        object: "invoiceitem",
        period: %{end: subscription.current_period_end, start: subscription.current_period_start},
        price: price,
        proration: false,
        quantity: quantity,
        subscription: subscription.id,
        subscription_item: item.id,
        type: "invoiceitem",
        unit_amount_excluding_tax: unit_amount
      }
    end)
  end

  defp line_description(price, true = _trial?), do: "Trial period for #{price[:nickname] || "Subscription"}"
  defp line_description(price, _trial?), do: price[:nickname] || "Subscription"

  defp amounts(lines, subscription, params) do
    subtotal = lines |> Enum.map(& &1.amount) |> Enum.sum()
    currency = Proration.invoice_currency(lines)
    {lines, totals} = AutomaticTax.apply_to_line_items(lines, params, :invoice)
    discount = Discounts.amount(subscription.discount, subtotal, currency)
    before_discount = if(AutomaticTax.enabled?(params), do: totals.total, else: subtotal)

    amounts = %{
      currency: currency,
      discount: discount,
      subtotal: subtotal,
      tax: totals.amount_tax,
      total: max(before_discount - discount, 0),
      total_details: Map.put(totals.total_details, :amount_discount, discount),
      total_discount_amounts: discount_amounts(subscription.discount, discount)
    }

    {lines, amounts}
  end

  defp discount_amounts(%{id: discount_id}, amount) when amount > 0, do: [%{amount: amount, discount: discount_id}]
  defp discount_amounts(_discount, _amount), do: []

  # The invoice as it is finalized: open, with nothing paid or attempted yet.
  defp build_invoice(invoice_id, subscription, params, amounts, outcome) do
    now = PaperTiger.now()

    %{
      amount_due: amounts.total,
      amount_paid: 0,
      amount_remaining: amounts.total,
      attempt_count: 0,
      attempted: false,
      auto_advance: false,
      automatic_tax: AutomaticTax.automatic_tax(params, :invoice),
      billing_reason: "subscription_create",
      charge: nil,
      collection_method: subscription.collection_method,
      created: now,
      currency: amounts.currency,
      customer: subscription.customer,
      due_date: due_date(subscription, outcome, now),
      hosted_invoice_url: "https://invoice.stripe.com/i/#{invoice_id}",
      id: invoice_id,
      invoice_pdf: "https://pay.stripe.com/invoice/#{invoice_id}/pdf",
      lines: %{data: [], has_more: false, object: "list", url: "/v1/invoices/#{invoice_id}/lines"},
      livemode: false,
      metadata: %{},
      number: generate_id("inv"),
      object: "invoice",
      paid: false,
      paid_out_of_band: false,
      payment_intent: nil,
      period_end: now + 30 * 86_400,
      period_start: now,
      status: "open",
      status_transitions: %{
        finalized_at: now,
        marked_uncollectible_at: nil,
        paid_at: nil,
        voided_at: nil
      },
      subscription: subscription.id,
      subtotal: amounts.subtotal,
      tax: amounts.tax,
      total: amounts.total,
      total_details: amounts.total_details,
      total_discount_amounts: amounts.total_discount_amounts
    }
  end

  defp due_date(subscription, :sent, now) do
    now + (Map.get(subscription, :days_until_due) || @default_days_until_due) * 86_400
  end

  defp due_date(_subscription, _outcome, _now), do: nil

  ## Settling

  defp settle_outcome(%{invoice: invoice, outcome: :nothing_to_pay}), do: mark_paid(invoice, %{})

  defp settle_outcome(%{invoice: invoice, outcome: :paid_out_of_band}) do
    mark_paid(invoice, %{paid_out_of_band: true})
  end

  defp settle_outcome(%{invoice: invoice, outcome: :sent}), do: invoice
  defp settle_outcome(%{invoice: invoice, outcome: :awaiting_payment}), do: invoice

  defp settle_outcome(%{invoice: invoice, outcome: :charged, payment_intent: payment_intent}) do
    {:ok, succeeded} =
      payment_intent
      |> Map.merge(%{amount_received: invoice.total, status: "succeeded"})
      |> PaymentIntents.update()

    # Stores the charge on the PaymentIntent and emits charge.succeeded.
    {:ok, charge} = ChargeHelper.create_for_payment_intent(succeeded)
    {:ok, succeeded} = PaymentIntents.get(succeeded.id)
    :telemetry.execute([:paper_tiger, :payment_intent, :succeeded], %{}, %{object: succeeded})

    mark_paid(invoice, %{attempt_count: 1, attempted: true, charge: charge.id})
  end

  defp settle_outcome(%{invoice: invoice, outcome: {:declined, payment_method, decline_code}} = plan) do
    error = PaperTiger.Error.card_declined(code: decline_code)

    # Emits charge.failed.
    {:ok, charge} = ChargeHelper.create_failed_for_payment_intent(plan.payment_intent, error)

    last_payment_error =
      error
      |> PaperTiger.Error.to_json()
      |> Map.fetch!(:error)
      |> Map.merge(%{charge: charge.id, payment_method: payment_method})

    {:ok, failed} =
      plan.payment_intent
      |> Map.merge(%{
        last_payment_error: last_payment_error,
        latest_charge: charge.id,
        payment_method: nil,
        status: "requires_payment_method"
      })
      |> PaymentIntents.update()

    :telemetry.execute([:paper_tiger, :payment_intent, :payment_failed], %{}, %{object: failed})

    {:ok, invoice} =
      invoice
      |> Map.merge(%{attempt_count: 1, attempted: true, charge: charge.id})
      |> Invoices.update()

    :telemetry.execute([:paper_tiger, :invoice, :payment_failed], %{}, %{object: invoice})
    invoice
  end

  defp mark_paid(invoice, changes) do
    now = PaperTiger.now()

    {:ok, paid} =
      invoice
      |> Map.merge(%{
        amount_paid: invoice.total,
        amount_remaining: 0,
        paid: true,
        status: "paid",
        status_transitions: Map.put(invoice.status_transitions, :paid_at, now)
      })
      |> Map.merge(changes)
      |> Invoices.update()

    :telemetry.execute([:paper_tiger, :invoice, :paid], %{}, %{object: paid})
    :telemetry.execute([:paper_tiger, :invoice, :payment_succeeded], %{}, %{object: paid})
    paid
  end

  # The PaymentIntent as it is created, before the payment is attempted: a
  # credential to charge leaves it ready to confirm, none leaves it waiting
  # for a payment method.
  defp insert_payment_intent(%{outcome: outcome}) when outcome in [:nothing_to_pay, :paid_out_of_band, :sent], do: nil

  defp insert_payment_intent(%{credential: credential, invoice: invoice}) do
    id = generate_id("pi")

    {:ok, payment_intent} =
      PaymentIntents.insert(%{
        amount: invoice.total,
        amount_capturable: 0,
        amount_received: 0,
        canceled_at: nil,
        cancellation_reason: nil,
        capture_method: "automatic",
        client_secret: id <> "_secret_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower),
        confirmation_method: "automatic",
        created: invoice.created,
        currency: invoice.currency,
        customer: invoice.customer,
        id: id,
        invoice: invoice.id,
        last_payment_error: nil,
        latest_charge: nil,
        livemode: false,
        metadata: %{},
        next_action: nil,
        object: "payment_intent",
        payment_method: credential_id(credential, :payment_method),
        payment_method_types: ["card"],
        source: credential_id(credential, :source),
        status: if(credential, do: "requires_confirmation", else: "requires_payment_method")
      })

    payment_intent
  end

  defp credential_id({type, id}, type), do: id
  defp credential_id(_credential, _type), do: nil
end
