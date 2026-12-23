defmodule PaperTiger.InvoicePayment do
  @moduledoc """
  What follows when an open invoice gets paid after it was issued.

  A subscription whose first invoice could not be paid starts `incomplete`,
  with the invoice open and its PaymentIntent waiting for a payment method.
  There are two ways to pay it, and each has to bring the other objects along:

  - Confirming (or capturing) the invoice's PaymentIntent pays the invoice.
    `payment_intent_succeeded/1` credits the invoice with what the
    PaymentIntent collected and records the charge.
  - Paying the invoice (`POST /v1/invoices/:id/pay`) settles its
    PaymentIntent. `invoice_paid/2` marks that succeeded and charges it,
    unless the invoice was paid out of band.

  Once the invoice is fully paid, its subscription leaves the status that
  said payment was owed (`incomplete`, `past_due` or `unpaid`) and becomes
  `active`, with a `customer.subscription.updated` event naming the status it
  left. If the invoice was a renewal the billing engine could not collect,
  the subscription's billing period moves on as it would have, so the engine
  does not bill that period again.

  ## What a PaymentIntent has to match

  A succeeded PaymentIntent pays an invoice only if the invoice names it as
  its `payment_intent`, the two are in the same currency, and they are not
  for different customers. It pays as much as it collected: one for less than
  the invoice leaves the rest outstanding and the invoice open.

  ## Not modelled

  An invoice whose PaymentIntent is waiting for capture or is processing is
  marked paid by `POST /v1/invoices/:id/pay` without that PaymentIntent
  changing. Two requests paying the same invoice at the same moment are not
  serialized against each other.
  """

  import PaperTiger.Resource, only: [generate_id: 1]

  alias PaperTiger.BillingEngine
  alias PaperTiger.ChargeHelper
  alias PaperTiger.Shapes
  alias PaperTiger.Store.Invoices
  alias PaperTiger.Store.PaymentIntents
  alias PaperTiger.Store.SubscriptionItems
  alias PaperTiger.Store.Subscriptions

  @payable_invoice_statuses ~w(open uncollectible)
  @unsettled_payment_intent_statuses ~w(requires_payment_method requires_confirmation requires_action)
  @payment_owed_statuses ~w(incomplete past_due unpaid)

  @doc """
  Credits the invoice a succeeded PaymentIntent belongs to with what it
  collected, and settles that invoice's subscription once nothing is left to
  pay. Does nothing for a PaymentIntent with no invoice, or one that does not
  match its invoice. Returns `:ok` either way.
  """
  @spec payment_intent_succeeded(map()) :: :ok
  def payment_intent_succeeded(%{status: "succeeded"} = payment_intent) do
    with invoice_id when is_binary(invoice_id) <- Map.get(payment_intent, :invoice),
         {:ok, %{status: status} = invoice} when status in @payable_invoice_statuses <- Invoices.get(invoice_id),
         true <- pays?(payment_intent, invoice) do
      collected = Map.get(payment_intent, :amount_received) || Map.get(payment_intent, :amount, 0)
      credit(invoice, collected, Map.get(payment_intent, :latest_charge))
    else
      _no_matching_open_invoice -> :ok
    end
  end

  def payment_intent_succeeded(_payment_intent), do: :ok

  @doc """
  Brings an invoice's PaymentIntent and subscription into line once
  `POST /v1/invoices/:id/pay` has marked the invoice paid. Returns the
  invoice, with `charge` and the attempt counters set when a charge was made.

  ## Options

  - `:paid_out_of_band` - no payment is recorded: the PaymentIntent is left
    as it was and only the subscription is settled.
  - `:payment_method` - the payment method to record on the PaymentIntent.
  """
  @spec invoice_paid(map(), keyword()) :: map()
  def invoice_paid(invoice, opts \\ []) do
    invoice =
      if Keyword.get(opts, :paid_out_of_band, false) do
        invoice
      else
        settle_payment_intent(invoice, Keyword.get(opts, :payment_method))
      end

    settle_subscription(invoice)
    invoice
  end

  @doc """
  Pays an open invoice in full with `payment_method`: marks it paid, settles
  its PaymentIntent with a charge, emits the invoice's paid events and settles
  its subscription. Returns the paid invoice.
  """
  @spec pay_open_invoice(map(), String.t() | nil) :: map()
  def pay_open_invoice(invoice, payment_method) do
    {:ok, paid} =
      invoice
      |> Map.merge(%{
        amount_paid: Map.get(invoice, :amount_due, 0),
        amount_remaining: 0,
        paid: true,
        status: "paid",
        status_transitions: put_paid_at(invoice)
      })
      |> Invoices.update()

    paid = invoice_paid(paid, payment_method: payment_method)
    emit_paid(paid)
    paid
  end

  ## A succeeded PaymentIntent

  defp pays?(payment_intent, invoice) do
    Map.get(invoice, :payment_intent) == payment_intent.id and
      Map.get(payment_intent, :currency) == Map.get(invoice, :currency) and
      same_customer?(Map.get(payment_intent, :customer), Map.get(invoice, :customer))
  end

  defp same_customer?(payer, billed) when is_binary(payer) and is_binary(billed), do: payer == billed
  defp same_customer?(_payer, _billed), do: true

  # The invoice is credited with what was collected, up to what it still owes.
  defp credit(invoice, collected, charge_id) do
    remaining = Map.get(invoice, :amount_remaining) || Map.get(invoice, :amount_due, 0)
    credited = min(remaining, collected)
    paid_in_full? = credited >= remaining

    {:ok, credited_invoice} =
      invoice
      |> Map.merge(%{
        amount_paid: Map.get(invoice, :amount_paid, 0) + credited,
        amount_remaining: remaining - credited,
        attempt_count: (Map.get(invoice, :attempt_count) || 0) + 1,
        attempted: true,
        charge: charge_id
      })
      |> then(fn invoice ->
        if paid_in_full? do
          Map.merge(invoice, %{paid: true, status: "paid", status_transitions: put_paid_at(invoice)})
        else
          invoice
        end
      end)
      |> Invoices.update()

    if paid_in_full? do
      emit_paid(credited_invoice)
      settle_subscription(credited_invoice)
    else
      :telemetry.execute([:paper_tiger, :invoice, :updated], %{}, %{object: credited_invoice})
    end

    :ok
  end

  ## A paid invoice

  defp settle_payment_intent(invoice, payment_method) do
    with payment_intent_id when is_binary(payment_intent_id) <- Map.get(invoice, :payment_intent),
         {:ok, payment_intent} <- PaymentIntents.get(payment_intent_id) do
      case payment_intent.status do
        status when status in @unsettled_payment_intent_statuses ->
          charge(invoice, payment_intent, payment_method)

        "canceled" ->
          # A canceled PaymentIntent cannot be charged, so the invoice gets a
          # new one, as Stripe gives it.
          replacement = replace_payment_intent(invoice, payment_intent)
          charge(invoice, replacement, payment_method)

        _succeeded_or_in_flight ->
          invoice
      end
    else
      _no_payment_intent -> invoice
    end
  end

  defp charge(invoice, payment_intent, payment_method) do
    {:ok, succeeded} =
      payment_intent
      |> Map.merge(%{
        amount_received: Map.get(payment_intent, :amount, 0),
        last_payment_error: nil,
        payment_method: payment_method || Map.get(payment_intent, :payment_method),
        status: "succeeded"
      })
      |> PaymentIntents.update()

    # Stores the charge on the PaymentIntent and emits charge.succeeded, so
    # the succeeded event that follows carries its latest_charge.
    {:ok, charge} = ChargeHelper.create_for_payment_intent(succeeded)
    {:ok, succeeded} = PaymentIntents.get(succeeded.id)
    :telemetry.execute([:paper_tiger, :payment_intent, :succeeded], %{}, %{object: succeeded})

    {:ok, invoice} =
      invoice
      |> Map.merge(%{
        attempt_count: (Map.get(invoice, :attempt_count) || 0) + 1,
        attempted: true,
        charge: charge.id,
        payment_intent: succeeded.id
      })
      |> Invoices.update()

    invoice
  end

  defp replace_payment_intent(invoice, canceled) do
    id = generate_id("pi")

    {:ok, replacement} =
      canceled
      |> Map.merge(%{
        amount_received: 0,
        canceled_at: nil,
        cancellation_reason: nil,
        client_secret: id <> "_secret_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower),
        created: PaperTiger.now(),
        id: id,
        invoice: invoice.id,
        last_payment_error: nil,
        latest_charge: nil,
        status: "requires_confirmation"
      })
      |> PaymentIntents.insert()

    :telemetry.execute([:paper_tiger, :payment_intent, :created], %{}, %{object: replacement})
    replacement
  end

  ## The subscription

  defp settle_subscription(invoice) do
    with subscription_id when is_binary(subscription_id) <- Map.get(invoice, :subscription),
         {:ok, subscription} <- Subscriptions.get(subscription_id),
         true <- Map.get(subscription, :latest_invoice) in [nil, invoice.id] do
      subscription
      |> activate()
      |> advance_period_if_due(invoice)

      :ok
    else
      _not_the_latest_invoice -> :ok
    end
  end

  defp activate(%{status: status} = subscription) when status in @payment_owed_statuses do
    {:ok, active} = subscription |> Map.put(:status, "active") |> Subscriptions.update()

    items =
      :subscription
      |> SubscriptionItems.find_by(active.id)
      |> Enum.sort_by(& &1.created, :asc)

    :telemetry.execute([:paper_tiger, :subscription, :updated], %{}, %{
      object: Shapes.with_items(active, items),
      previous_attributes: %{status: status}
    })

    active
  end

  defp activate(subscription), do: subscription

  # A renewal invoice the billing engine could not collect leaves the
  # subscription in the period it was billing for. Paying it by hand moves the
  # period on as a collected renewal would have; otherwise the engine would
  # find the period still due and bill it a second time.
  defp advance_period_if_due(subscription, %{billing_reason: "subscription_cycle"}) do
    period_end = Map.get(subscription, :current_period_end)

    if is_integer(period_end) and period_end <= PaperTiger.now() do
      BillingEngine.advance_period(subscription)
    end

    :ok
  end

  defp advance_period_if_due(_subscription, _invoice), do: :ok

  ## Shared

  defp put_paid_at(invoice) do
    Map.put(Map.get(invoice, :status_transitions) || %{}, :paid_at, PaperTiger.now())
  end

  defp emit_paid(invoice) do
    :telemetry.execute([:paper_tiger, :invoice, :paid], %{}, %{object: invoice})
    :telemetry.execute([:paper_tiger, :invoice, :payment_succeeded], %{}, %{object: invoice})
  end
end
