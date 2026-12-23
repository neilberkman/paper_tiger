defmodule PaperTiger.Resources.PaymentIntentConfirmTest do
  @moduledoc """
  Tests for the POST /v1/payment_intents/:id/confirm endpoint.

  Verifies:
  1. Confirming a PI transitions it to "succeeded", creates a charge and balance transaction
  2. Confirming an already-succeeded PI returns 400
  3. Confirming a non-existent PI returns 404
  """

  use PaperTiger.RouterCase, async: true, api_key: "sk_test_pi_confirm_key"

  setup :checkout_paper_tiger

  describe "POST /v1/payment_intents/:id/confirm" do
    test "confirms a PI and creates charge + balance transaction" do
      # Create customer
      cust_conn = request(:post, "/v1/customers", %{"email" => "confirm@example.com"})
      customer_id = json_response(cust_conn)["id"]

      # Create payment method
      pm_conn = request(:post, "/v1/payment_methods", %{"type" => "card"})
      pm_id = json_response(pm_conn)["id"]

      # Attach PM to customer
      request(:post, "/v1/payment_methods/#{pm_id}/attach", %{"customer" => customer_id})

      # Create PI with amount/currency/customer/payment_method
      pi_conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 5000,
          "currency" => "usd",
          "customer" => customer_id,
          "payment_method" => pm_id
        })

      assert pi_conn.status == 200
      pi = json_response(pi_conn)
      pi_id = pi["id"]
      assert pi["status"] == "requires_confirmation"

      # Confirm the PI
      confirm_conn = request(:post, "/v1/payment_intents/#{pi_id}/confirm")

      assert confirm_conn.status == 200
      confirmed = json_response(confirm_conn)
      assert confirmed["id"] == pi_id
      assert confirmed["status"] == "succeeded"
      assert confirmed["amount_capturable"] == 0
      assert confirmed["amount_received"] == 5000
      assert confirmed["latest_charge"] != nil
      assert String.starts_with?(confirmed["latest_charge"], "ch_")

      # Verify charge is retrievable with correct fields
      ch_conn = request(:get, "/v1/charges/#{confirmed["latest_charge"]}")
      assert ch_conn.status == 200
      ch = json_response(ch_conn)
      assert ch["amount"] == 5000
      assert ch["currency"] == "usd"
      assert ch["payment_intent"] == pi_id
      assert ch["status"] == "succeeded"
      assert ch["captured"] == true
      assert ch["amount_captured"] == 5000
      assert ch["customer"] == customer_id
      assert ch["payment_method"] == pm_id

      # Verify balance transaction exists
      assert ch["balance_transaction"] != nil
      assert String.starts_with?(ch["balance_transaction"], "txn_")
      bt_conn = request(:get, "/v1/balance_transactions/#{ch["balance_transaction"]}")
      assert bt_conn.status == 200
      bt = json_response(bt_conn)
      assert bt["amount"] == 5000
      assert bt["type"] == "charge"
    end

    test "returns error when confirming already succeeded PI" do
      # Create and confirm a PI
      pi_conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 1000,
          "currency" => "usd"
        })

      pi_id = json_response(pi_conn)["id"]

      # First confirm
      confirm_conn = request(:post, "/v1/payment_intents/#{pi_id}/confirm")
      assert confirm_conn.status == 200

      # Second confirm should fail
      retry_conn = request(:post, "/v1/payment_intents/#{pi_id}/confirm")
      assert retry_conn.status == 400
      error = json_response(retry_conn)
      assert error["error"]["type"] == "invalid_request_error"
      assert error["error"]["message"] =~ "does not allow confirmation"
    end

    test "returns 404 for non-existent PI" do
      conn = request(:post, "/v1/payment_intents/pi_nonexistent/confirm")

      assert conn.status == 404
      error = json_response(conn)
      assert error["error"]["type"] == "invalid_request_error"
    end
  end

  describe "POST /v1/payment_intents with confirm=true" do
    test "confirms in the same request and creates the charge" do
      conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 5000,
          "confirm" => true,
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })

      assert conn.status == 200
      pi = json_response(conn)
      assert pi["status"] == "succeeded"
      assert pi["amount_received"] == 5000
      assert String.starts_with?(pi["latest_charge"], "ch_")

      charge = json_response(request(:get, "/v1/charges/#{pi["latest_charge"]}"))
      assert charge["payment_intent"] == pi["id"]
      assert charge["amount"] == 5000
      assert charge["captured"] == true
    end

    test "accepts the string form that form-encoded SDK requests send" do
      conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 1200,
          "confirm" => "true",
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })

      assert conn.status == 200
      assert json_response(conn)["status"] == "succeeded"
    end

    test "leaves the intent unconfirmed when confirm is false" do
      conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 1200,
          "confirm" => "false",
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })

      assert conn.status == 200
      pi = json_response(conn)
      assert pi["status"] == "requires_confirmation"
      assert pi["latest_charge"] == nil
    end

    test "stops at requires_capture for capture_method=manual" do
      conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 3000,
          "capture_method" => "manual",
          "confirm" => true,
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })

      assert conn.status == 200
      pi = json_response(conn)
      assert pi["status"] == "requires_capture"
      assert pi["amount_capturable"] == 3000
      assert pi["amount_received"] == 0
    end

    test "emits payment_intent.created before payment_intent.succeeded" do
      handler_id = "confirm-on-create-order-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach_many(
          handler_id,
          [[:paper_tiger, :payment_intent, :created], [:paper_tiger, :payment_intent, :succeeded]],
          &__MODULE__.forward_event/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 700,
          "confirm" => true,
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })

      assert received_events(json_response(conn)["id"]) == [:created, :succeeded]
    end

    test "a refused confirmation creates no payment intent" do
      conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => 900,
          "automatic_payment_methods" => %{"enabled" => true},
          "confirm" => true,
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "return_url"

      assert json_response(request(:get, "/v1/payment_intents"))["data"] == []
      assert json_response(request(:get, "/v1/events?limit=100"))["data"] == []
    end
  end

  @doc false
  def forward_event([:paper_tiger, :payment_intent, name], _measurements, %{object: object}, test_pid) do
    send(test_pid, {:payment_intent_event, name, object.id})
  end

  # Telemetry handlers are global, so events from concurrently running tests
  # arrive here too; keep only this test's payment intent, in arrival order.
  defp received_events(payment_intent_id, received \\ []) do
    receive do
      {:payment_intent_event, name, ^payment_intent_id} -> received_events(payment_intent_id, [name | received])
      {:payment_intent_event, _name, _other_id} -> received_events(payment_intent_id, received)
    after
      0 -> Enum.reverse(received)
    end
  end
end
