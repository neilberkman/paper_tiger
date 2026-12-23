defmodule PaperTiger.Resources.CustomerSourceTest do
  @moduledoc """
  Cards and bank accounts at the paths Stripe serves them:
  `/v1/customers/:customer/sources`, `/cards` and `/bank_accounts`.
  """

  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  setup do
    customer = json_response(request(:post, "/v1/customers", %{"email" => "sources@example.test"}))
    %{customer: customer, path: "/v1/customers/#{customer["id"]}"}
  end

  describe "POST /v1/customers/:customer/sources" do
    test "attaches a card from a test token and makes it the default source", %{customer: customer, path: path} do
      conn = request(:post, "#{path}/sources", %{"source" => "tok_visa"})

      assert conn.status == 200
      card = json_response(conn)
      assert card["object"] == "card"
      assert String.starts_with?(card["id"], "card_")
      assert card["customer"] == customer["id"]
      assert card["brand"] == "Visa"
      assert card["last4"] == "4242"

      assert json_response(request(:get, path))["default_source"] == card["id"]
    end

    test "attaches a card from a token created through /v1/tokens", %{path: path} do
      token =
        request(:post, "/v1/tokens", %{
          "card" => %{"cvc" => "123", "exp_month" => "12", "exp_year" => "2031", "number" => "5555555555554444"}
        })
        |> json_response()

      conn = request(:post, "#{path}/sources", %{"metadata" => %{"label" => "work"}, "source" => token["id"]})

      assert conn.status == 200
      card = json_response(conn)
      assert card["brand"] == "MasterCard"
      assert card["last4"] == "4444"
      assert card["metadata"] == %{"label" => "work"}
    end

    test "attaches a bank account from account details, unverified", %{path: path} do
      conn =
        request(:post, "#{path}/sources", %{
          "source" => %{
            "account_holder_name" => "Jane Doe",
            "account_number" => "000123456789",
            "country" => "US",
            "currency" => "usd",
            "object" => "bank_account",
            "routing_number" => "110000000"
          }
        })

      assert conn.status == 200
      bank_account = json_response(conn)
      assert bank_account["object"] == "bank_account"
      assert String.starts_with?(bank_account["id"], "ba_")
      assert bank_account["last4"] == "6789"
      assert bank_account["status"] == "new"
    end

    test "uses a created token once, and a named test token any number of times", %{path: path} do
      token =
        request(:post, "/v1/tokens", %{
          "card" => %{"exp_month" => "12", "exp_year" => "2031", "number" => "4242424242424242"}
        })
        |> json_response()

      assert request(:post, "#{path}/sources", %{"source" => token["id"]}).status == 200
      assert json_response(request(:get, "/v1/tokens/#{token["id"]}"))["used"] == true

      reused = request(:post, "#{path}/sources", %{"source" => token["id"]})
      assert reused.status == 400
      assert json_response(reused)["error"]["code"] == "token_already_used"

      assert request(:post, "#{path}/sources", %{"source" => "tok_visa"}).status == 200
      assert request(:post, "#{path}/sources", %{"source" => "tok_visa"}).status == 200
    end

    test "leaves the default source alone when the customer already has one", %{path: path} do
      first = json_response(request(:post, "#{path}/sources", %{"source" => "tok_visa"}))
      _second = json_response(request(:post, "#{path}/sources", %{"source" => "tok_mastercard"}))

      assert json_response(request(:get, path))["default_source"] == first["id"]
    end

    test "requires source", %{path: path} do
      conn = request(:post, "#{path}/sources", %{})

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "source"
    end

    test "returns 404 for an unknown token and for an unknown customer", %{path: path} do
      conn = request(:post, "#{path}/sources", %{"source" => "tok_missing"})
      assert conn.status == 404
      assert json_response(conn)["error"]["message"] == "No such token: 'tok_missing'"

      conn = request(:post, "/v1/customers/cus_missing/sources", %{"source" => "tok_visa"})
      assert conn.status == 404
      assert json_response(conn)["error"]["message"] == "No such customer: 'cus_missing'"
    end
  end

  describe "sources of one customer" do
    setup %{path: path} do
      card = json_response(request(:post, "#{path}/sources", %{"source" => "tok_visa"}))

      bank_account =
        request(:post, "#{path}/sources", %{
          "source" => %{"account_number" => "000123456789", "object" => "bank_account", "routing_number" => "110000000"}
        })
        |> json_response()

      %{bank_account: bank_account, card: card}
    end

    test "lists both kinds, and narrows by object", %{bank_account: bank_account, card: card, path: path} do
      all = json_response(request(:get, "#{path}/sources"))
      assert all["object"] == "list"
      assert all["url"] == "#{path}/sources"
      assert Enum.sort(Enum.map(all["data"], & &1["id"])) == Enum.sort([card["id"], bank_account["id"]])

      cards = json_response(request(:get, "#{path}/sources", %{"object" => "card"}))
      assert Enum.map(cards["data"], & &1["id"]) == [card["id"]]

      bank_accounts = json_response(request(:get, "#{path}/sources", %{"object" => "bank_account"}))
      assert Enum.map(bank_accounts["data"], & &1["id"]) == [bank_account["id"]]
    end

    test "retrieves and updates a card", %{card: card, path: path} do
      assert json_response(request(:get, "#{path}/sources/#{card["id"]}"))["id"] == card["id"]

      conn = request(:post, "#{path}/sources/#{card["id"]}", %{"exp_year" => "2040", "name" => "Jane Doe"})

      assert conn.status == 200
      updated = json_response(conn)
      assert updated["exp_year"] == 2040
      assert updated["name"] == "Jane Doe"
      assert updated["last4"] == "4242"
    end

    test "verifies a bank account, and refuses to verify a card", %{bank_account: bank_account, card: card, path: path} do
      verify = fn amounts -> request(:post, "#{path}/sources/#{bank_account["id"]}/verify", amounts) end

      assert verify.(%{}).status == 400
      assert verify.(%{"amounts" => ["32"]}).status == 400

      wrong = verify.(%{"amounts" => ["1", "2"]})
      assert wrong.status == 400
      assert json_response(wrong)["error"]["code"] == "bank_account_verification_failed"
      assert json_response(request(:get, "#{path}/sources/#{bank_account["id"]}"))["status"] == "new"

      conn = verify.(%{"amounts" => ["45", "32"]})
      assert conn.status == 200
      assert json_response(conn)["status"] == "verified"

      conn = request(:post, "#{path}/sources/#{card["id"]}/verify", %{"amounts" => ["32", "45"]})
      assert conn.status == 400
    end

    test "detaching the default source promotes the remaining one", %{
      bank_account: bank_account,
      card: card,
      path: path
    } do
      assert json_response(request(:get, path))["default_source"] == card["id"]

      conn = request(:delete, "#{path}/sources/#{card["id"]}")

      assert conn.status == 200
      assert json_response(conn) == %{"deleted" => true, "id" => card["id"], "object" => "card"}
      assert request(:get, "#{path}/sources/#{card["id"]}").status == 404
      assert json_response(request(:get, path))["default_source"] == bank_account["id"]
    end

    test "reports another customer's source as missing", %{card: card} do
      other = json_response(request(:post, "/v1/customers", %{"email" => "other@example.test"}))

      conn = request(:get, "/v1/customers/#{other["id"]}/sources/#{card["id"]}")

      assert conn.status == 404
      assert json_response(conn)["error"]["message"] == "No such source: '#{card["id"]}'"
      assert request(:delete, "/v1/customers/#{other["id"]}/sources/#{card["id"]}").status == 404
    end
  end

  describe "the single-kind paths" do
    test "/cards attaches, lists and retrieves cards only", %{path: path} do
      card = json_response(request(:post, "#{path}/cards", %{"source" => "tok_visa"}))
      assert card["object"] == "card"

      listed = json_response(request(:get, "#{path}/cards"))
      assert listed["url"] == "#{path}/cards"
      assert Enum.map(listed["data"], & &1["id"]) == [card["id"]]
      assert request(:get, "#{path}/cards/#{card["id"]}").status == 200
      assert request(:get, "#{path}/bank_accounts/#{card["id"]}").status == 404
    end

    test "/bank_accounts refuses a card token and verifies a bank account", %{path: path} do
      assert request(:post, "#{path}/bank_accounts", %{"source" => "tok_visa"}).status == 400

      bank_account =
        request(:post, "#{path}/bank_accounts", %{
          "source" => %{"account_number" => "000123456789", "object" => "bank_account", "routing_number" => "110000000"}
        })
        |> json_response()

      conn = request(:post, "#{path}/bank_accounts/#{bank_account["id"]}/verify", %{"amounts" => ["32", "45"]})
      assert conn.status == 200
      assert json_response(conn)["status"] == "verified"
    end
  end
end
