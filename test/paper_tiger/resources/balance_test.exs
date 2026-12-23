defmodule PaperTiger.Resources.BalanceTest do
  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  describe "GET /v1/balance" do
    test "reports a zero balance before any money has moved" do
      conn = request(:get, "/v1/balance")

      assert conn.status == 200
      balance = json_response(conn)
      assert balance["object"] == "balance"
      assert balance["livemode"] == false
      assert balance["available"] == [%{"amount" => 0, "currency" => "usd", "source_types" => %{"card" => 0}}]
      assert balance["pending"] == [%{"amount" => 0, "currency" => "usd", "source_types" => %{"card" => 0}}]
    end

    test "counts a new charge's net as pending, less what is refunded" do
      payment_intent =
        request(:post, "/v1/payment_intents", %{
          "amount" => "10000",
          "confirm" => "true",
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })
        |> json_response()

      charge_transaction = balance_transaction_for(payment_intent["latest_charge"])
      assert charge_transaction["net"] == 10_000 - charge_transaction["fee"]

      assert pending_amount("usd") == charge_transaction["net"]
      assert available_amount("usd") == 0

      refund =
        json_response(request(:post, "/v1/refunds", %{"amount" => "2500", "payment_intent" => payment_intent["id"]}))

      refund_transaction = json_response(request(:get, "/v1/balance_transactions/#{refund["balance_transaction"]}"))

      assert pending_amount("usd") + available_amount("usd") == charge_transaction["net"] + refund_transaction["net"]
    end
  end

  defp balance_transaction_for(charge_id) do
    charge = json_response(request(:get, "/v1/charges/#{charge_id}"))
    json_response(request(:get, "/v1/balance_transactions/#{charge["balance_transaction"]}"))
  end

  defp pending_amount(currency), do: amount("pending", currency)
  defp available_amount(currency), do: amount("available", currency)

  defp amount(heading, currency) do
    request(:get, "/v1/balance")
    |> json_response()
    |> Map.fetch!(heading)
    |> Enum.find(&(&1["currency"] == currency))
    |> Map.fetch!("amount")
  end
end
