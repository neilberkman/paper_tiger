defmodule PaperTiger.Resources.TokenTest do
  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  describe "POST /v1/tokens" do
    test "keeps the card details it was given" do
      conn =
        request(:post, "/v1/tokens", %{
          "card" => %{"cvc" => "123", "exp_month" => "12", "exp_year" => "2031", "number" => "4242424242424242"}
        })

      assert conn.status == 200
      token = json_response(conn)
      assert String.starts_with?(token["id"], "tok_")
      assert token["type"] == "card"
      assert token["card"]["brand"] == "Visa"
      assert token["card"]["last4"] == "4242"
      assert token["card"]["exp_month"] == 12
      assert token["card"]["exp_year"] == 2031

      assert json_response(request(:get, "/v1/tokens/#{token["id"]}"))["card"]["last4"] == "4242"
    end

    test "keeps the bank account details it was given" do
      conn =
        request(:post, "/v1/tokens", %{
          "bank_account" => %{
            "account_holder_name" => "Jane Doe",
            "account_number" => "000123456789",
            "country" => "US",
            "currency" => "usd",
            "routing_number" => "110000000"
          }
        })

      assert conn.status == 200
      token = json_response(conn)
      assert token["type"] == "bank_account"
      assert token["bank_account"]["last4"] == "6789"
      assert token["bank_account"]["routing_number"] == "110000000"
      assert token["bank_account"]["account_holder_name"] == "Jane Doe"
    end

    test "requires card or bank_account" do
      conn = request(:post, "/v1/tokens", %{})

      assert conn.status == 400
    end
  end
end
