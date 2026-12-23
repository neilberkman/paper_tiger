defmodule PaperTiger.IdempotencyErrorTest do
  @moduledoc """
  An idempotency key whose request ended in an error. A retry under the same
  key runs again; it must not get the 409 meant for a concurrent duplicate.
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

  test "a declined SetupIntent create can be retried under the same key" do
    headers = [{"idempotency-key", "declined-setup"}]
    params = %{"confirm" => "true", "payment_method" => "pm_card_chargeDeclinedInsufficientFunds"}

    assert request(:post, "/v1/setup_intents", params, headers).status == 402
    assert request(:post, "/v1/setup_intents", params, headers).status == 402
  end
end
