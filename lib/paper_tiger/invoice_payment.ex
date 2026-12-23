defmodule PaperTiger.InvoicePayment do
  @moduledoc """
  What follows when an open invoice gets paid after it was issued.

  A subscription whose first invoice could not be paid starts `incomplete`,
  with the invoice open and its PaymentIntent waiting for a payment method.
  There are two ways to pay it, and each has to bring the other objects along:

  - Confirming the invoice's PaymentIntent pays the invoice.
    `payment_intent_succeeded/1` marks it paid and records the charge.
  - Paying the invoice (`POST /v1/invoices/:id/pay`) settles its
    PaymentIntent. `invoice_paid/2` marks that succeeded and charges it,
    unless the invoice was paid out of band.

  Either way the subscription then leaves the status that said payment was
  owed (`incomplete`, `past_due` or `unpaid`) and becomes `active`, with a
  `customer.subscription.updated` event naming the status it left.
  """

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
  Pays the invoice a succeeded PaymentIntent belongs to, if it has one that is
  still open, and settles that invoice's subscription. Returns `:ok` either
  way.
  """
  @spec payment_intent_succeeded(map()) :: :ok
  def payment_intent_succeeded(%{status: "succeeded"} = payment_intent) do
    with invoice_id when is_binary(invoice_id) <- Map.get(payment_intent, :invoice),
         {:ok, %{status: status} = invoice} when status in @payable_invoice_statuses <- Invoices.get(invoice_id) do
      now = PaperTiger.now()

      {:ok, paid} =
        invoice
        |> Map.merge(%{
          amount_paid: Map.get(invoice, :amount_due, 0),
          amount_remaining: 0,
          attempt_count: (Map.get(invoice, :attempt_count) || 0) + 1,
          attempted: true,
          charge: Map.get(payment_intent, :latest_charge),
          paid: true,
          status: "paid",
          status_transitions: Map.put(Map.get(invoice, :status_transitions) || %{}, :paid_at, now)
        })
        |> Invoices.update()

      :telemetry.execute([:paper_tiger, :invoice, :paid], %{}, %{object: paid})
      :telemetry.execute([:paper_tiger, :invoice, :payment_succeeded], %{}, %{object: paid})

      settle_subscription(paid)
    else
      _no_open_invoice -> :ok
    end
  end

  def payment_intent_succeeded(_payment_intent), do: :ok

  @doc """
  Brings an invoice's PaymentIntent and subscription into line once the
  invoice has been marked paid. Returns the invoice, with `charge` set when a
  charge was made.

  With `paid_out_of_band: true` no payment is recorded: the PaymentIntent is
  left as it was and only the subscription is settled.
  """
  @spec invoice_paid(map(), keyword()) :: map()
  def invoice_paid(invoice, opts \\ []) do
    invoice =
      if Keyword.get(opts, :paid_out_of_band, false) do
        invoice
      else
        settle_payment_intent(invoice)
      end

    settle_subscription(invoice)
    invoice
  end

  defp settle_payment_intent(invoice) do
    with payment_intent_id when is_binary(payment_intent_id) <- Map.get(invoice, :payment_intent),
         {:ok, %{status: status} = payment_intent} when status in @unsettled_payment_intent_statuses <-
           PaymentIntents.get(payment_intent_id) do
      {:ok, succeeded} =
        payment_intent
        |> Map.merge(%{
          amount_received: Map.get(payment_intent, :amount, 0),
          last_payment_error: nil,
          status: "succeeded"
        })
        |> PaymentIntents.update()

      :telemetry.execute([:paper_tiger, :payment_intent, :succeeded], %{}, %{object: succeeded})
      {:ok, charge} = ChargeHelper.create_for_payment_intent(succeeded)

      {:ok, invoice} = invoice |> Map.put(:charge, charge.id) |> Invoices.update()
      invoice
    else
      _nothing_to_settle -> invoice
    end
  end

  defp settle_subscription(invoice) do
    with subscription_id when is_binary(subscription_id) <- Map.get(invoice, :subscription),
         {:ok, %{status: status} = subscription} when status in @payment_owed_statuses <-
           Subscriptions.get(subscription_id),
         true <- Map.get(subscription, :latest_invoice) in [nil, invoice.id] do
      {:ok, active} = subscription |> Map.put(:status, "active") |> Subscriptions.update()

      items =
        :subscription
        |> SubscriptionItems.find_by(active.id)
        |> Enum.sort_by(& &1.created, :asc)

      :telemetry.execute([:paper_tiger, :subscription, :updated], %{}, %{
        object: Shapes.with_items(active, items),
        previous_attributes: %{status: status}
      })

      :ok
    else
      _nothing_owed -> :ok
    end
  end
end
