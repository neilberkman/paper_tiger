defmodule PaperTiger.IdempotencySettlementTest do
  @moduledoc """
  What happens to an idempotency key once its request has a response. A retry
  under the same key must never get the 409 meant for a concurrent duplicate:
  after an error it runs again, after a success it is replayed.
  """

  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  test "a retry after a rejected request runs again and gets the same error" do
    headers = [{"idempotency-key", "rejected-then-retried"}]

    first = request(:post, "/v1/products", %{}, headers)
    assert first.status == 400

    second = request(:post, "/v1/products", %{}, headers)
    assert second.status == 400
    assert json_response(second)["error"]["param"] == "name"
  end

  test "a corrected request can reuse the key of a rejected one, and is then replayed" do
    headers = [{"idempotency-key", "rejected-then-corrected"}]

    assert request(:post, "/v1/products", %{}, headers).status == 400

    created = request(:post, "/v1/products", %{"name" => "Widget"}, headers)
    assert created.status == 200

    replayed = request(:post, "/v1/products", %{"name" => "Widget"}, headers)
    assert replayed.status == 200
    assert Plug.Conn.get_resp_header(replayed, "x-idempotency-cached") == ["true"]
    assert json_response(replayed)["id"] == json_response(created)["id"]
  end

  test "a successful action endpoint is replayed, not run twice" do
    headers = [{"idempotency-key", "confirm-once"}]

    payment_intent =
      request(:post, "/v1/payment_intents", %{
        "amount" => "1500",
        "currency" => "usd",
        "payment_method" => "pm_card_visa"
      })
      |> json_response()

    first = request(:post, "/v1/payment_intents/#{payment_intent["id"]}/confirm", %{}, headers)
    assert first.status == 200
    assert json_response(first)["status"] == "succeeded"

    # Run again, a confirm would be refused: the intent has already succeeded.
    second = request(:post, "/v1/payment_intents/#{payment_intent["id"]}/confirm", %{}, headers)
    assert second.status == 200
    assert Plug.Conn.get_resp_header(second, "x-idempotency-cached") == ["true"]
    assert json_response(second) == json_response(first)

    assert length(json_response(request(:get, "/v1/charges"))["data"]) == 1
  end

  test "a declined SetupIntent create can be retried under the same key" do
    headers = [{"idempotency-key", "declined-setup"}]
    params = %{"confirm" => "true", "payment_method" => "pm_card_chargeDeclinedInsufficientFunds"}

    assert request(:post, "/v1/setup_intents", params, headers).status == 402
    assert request(:post, "/v1/setup_intents", params, headers).status == 402
  end
end
