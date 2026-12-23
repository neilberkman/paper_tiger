defmodule PaperTiger.Resources.TopupTest do
  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  describe "POST /v1/topups" do
    test "creates a topup from amount and currency alone" do
      conn = request(:post, "/v1/topups", %{"amount" => "2000", "currency" => "usd"})

      assert conn.status == 200
      topup = json_response(conn)
      assert String.starts_with?(topup["id"], "tu_")
      assert topup["amount"] == 2000
      assert topup["description"] == nil
    end

    test "stores a description when one is given" do
      conn = request(:post, "/v1/topups", %{"amount" => "2000", "currency" => "usd", "description" => "Float"})

      assert conn.status == 200
      assert json_response(conn)["description"] == "Float"
    end

    test "requires amount and currency" do
      conn = request(:post, "/v1/topups", %{"currency" => "usd"})
      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "amount"

      conn = request(:post, "/v1/topups", %{"amount" => "2000"})
      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "currency"
    end
  end
end
