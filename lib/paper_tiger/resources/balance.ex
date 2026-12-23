defmodule PaperTiger.Resources.Balance do
  @moduledoc """
  Handles the Balance endpoint.

  ## Endpoints

  - GET /v1/balance - Retrieve the account balance

  The balance is the sum of the account's balance transactions, per currency.
  A transaction counts as `available` once its `available_on` time has passed
  on PaperTiger's clock, and as `pending` until then, so advancing time moves
  funds from one to the other. Under a `Stripe-Account` header the balance is
  the connected account's.

  ## Balance Object

      %{
        object: "balance",
        available: [%{amount: 9_410, currency: "usd", source_types: %{card: 9_410}}],
        pending: [%{amount: 0, currency: "usd", source_types: %{card: 0}}],
        livemode: false
      }
  """

  import PaperTiger.Resource

  alias PaperTiger.Store.BalanceTransactions

  @default_currency "usd"

  @doc """
  Retrieves the current account balance.
  """
  @spec retrieve(Plug.Conn.t()) :: Plug.Conn.t()
  def retrieve(conn) do
    now = PaperTiger.now()

    {available, pending} =
      PaperTiger.Connect.storage_namespace()
      |> BalanceTransactions.list_namespace()
      |> Enum.split_with(&available?(&1, now))

    currencies = Enum.uniq(Enum.map(available ++ pending, &currency/1)) |> default_currencies()

    json_response(conn, 200, %{
      available: totals(available, currencies),
      livemode: false,
      object: "balance",
      pending: totals(pending, currencies)
    })
  end

  defp available?(%{status: "available"}, _now), do: true
  defp available?(transaction, now), do: Map.get(transaction, :available_on, 0) <= now

  defp currency(transaction), do: Map.get(transaction, :currency) || @default_currency

  # Stripe lists a currency under both headings once the account has used it,
  # and reports a zero balance in its default currency before that.
  defp default_currencies([]), do: [@default_currency]
  defp default_currencies(currencies), do: Enum.sort(currencies)

  defp totals(transactions, currencies) do
    sums =
      Enum.reduce(transactions, %{}, fn transaction, acc ->
        Map.update(acc, currency(transaction), net(transaction), &(&1 + net(transaction)))
      end)

    Enum.map(currencies, fn currency ->
      amount = Map.get(sums, currency, 0)
      %{amount: amount, currency: currency, source_types: %{card: amount}}
    end)
  end

  defp net(transaction), do: Map.get(transaction, :net) || 0
end
