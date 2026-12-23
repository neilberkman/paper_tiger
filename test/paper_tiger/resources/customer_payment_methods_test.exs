defmodule PaperTiger.Resources.CustomerPaymentMethodsTest do
  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  setup do
    customer = json_response(request(:post, "/v1/customers", %{"email" => "pm-list@example.test"}))
    card = attach(customer, %{"type" => "card"})
    bank = attach(customer, %{"type" => "us_bank_account"})

    %{bank: bank, card: card, customer: customer, path: "/v1/customers/#{customer["id"]}/payment_methods"}
  end

  describe "GET /v1/customers/:customer/payment_methods" do
    test "lists the customer's payment methods", %{bank: bank, card: card, path: path} do
      conn = request(:get, path)

      assert conn.status == 200
      listed = json_response(conn)
      assert listed["object"] == "list"
      assert listed["url"] == path
      assert Enum.sort(Enum.map(listed["data"], & &1["id"])) == Enum.sort([card["id"], bank["id"]])
    end

    test "narrows the list by type", %{card: card, path: path} do
      listed = json_response(request(:get, path, %{"type" => "card"}))

      assert Enum.map(listed["data"], & &1["id"]) == [card["id"]]
    end

    test "ignores a type that is not a string", %{bank: bank, card: card, path: path} do
      conn = request(:get, "#{path}?type[foo]=bar")

      assert conn.status == 200
      assert Enum.sort(Enum.map(json_response(conn)["data"], & &1["id"])) == Enum.sort([card["id"], bank["id"]])
    end

    test "leaves out payment methods attached to other customers", %{card: card, path: path} do
      other = json_response(request(:post, "/v1/customers", %{"email" => "someone-else@example.test"}))
      attach(other, %{"type" => "card"})

      listed = json_response(request(:get, path, %{"type" => "card"}))

      assert Enum.map(listed["data"], & &1["id"]) == [card["id"]]
    end

    test "returns 404 for an unknown customer" do
      conn = request(:get, "/v1/customers/cus_missing/payment_methods")

      assert conn.status == 404
      assert json_response(conn)["error"]["message"] == "No such customer: 'cus_missing'"
    end
  end

  describe "GET /v1/customers/:customer/payment_methods/:payment_method" do
    test "retrieves one of the customer's payment methods", %{card: card, path: path} do
      conn = request(:get, "#{path}/#{card["id"]}")

      assert conn.status == 200
      assert json_response(conn)["id"] == card["id"]
    end

    test "reports another customer's payment method as missing", %{path: path} do
      other = json_response(request(:post, "/v1/customers", %{"email" => "someone-else@example.test"}))
      theirs = attach(other, %{"type" => "card"})

      assert request(:get, "#{path}/#{theirs["id"]}").status == 404
    end
  end

  describe "GET /v1/payment_methods" do
    test "narrows the list by type", %{bank: bank, customer: customer} do
      listed =
        request(:get, "/v1/payment_methods", %{"customer" => customer["id"], "type" => "us_bank_account"})
        |> json_response()

      assert Enum.map(listed["data"], & &1["id"]) == [bank["id"]]
    end
  end

  defp attach(customer, params) do
    payment_method = json_response(request(:post, "/v1/payment_methods", params))
    conn = request(:post, "/v1/payment_methods/#{payment_method["id"]}/attach", %{"customer" => customer["id"]})
    assert conn.status == 200
    json_response(conn)
  end
end
