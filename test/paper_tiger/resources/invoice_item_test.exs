defmodule PaperTiger.Resources.InvoiceItemTest do
  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  setup do
    customer = json_response(request(:post, "/v1/customers", %{"email" => "items@example.test"}))
    product = json_response(request(:post, "/v1/products", %{"name" => "Setup fee"}))

    price =
      request(:post, "/v1/prices", %{"currency" => "eur", "product" => product["id"], "unit_amount" => "750"})
      |> json_response()

    %{customer: customer, price: price}
  end

  describe "POST /v1/invoiceitems" do
    test "creates an item from amount and currency", %{customer: customer} do
      conn =
        request(:post, "/v1/invoiceitems", %{"amount" => "300", "currency" => "usd", "customer" => customer["id"]})

      assert conn.status == 200
      item = json_response(conn)
      assert item["amount"] == 300
      assert item["currency"] == "usd"
    end

    test "prices an item from pricing[price]", %{customer: customer, price: price} do
      conn =
        request(:post, "/v1/invoiceitems", %{
          "customer" => customer["id"],
          "pricing" => %{"price" => price["id"]},
          "quantity" => "3"
        })

      assert conn.status == 200
      item = json_response(conn)
      assert item["amount"] == 2250
      assert item["currency"] == "eur"
      assert item["quantity"] == 3
      assert item["price"]["id"] == price["id"]
    end

    test "prices an item from the older top-level price", %{customer: customer, price: price} do
      conn = request(:post, "/v1/invoiceitems", %{"customer" => customer["id"], "price" => price["id"]})

      assert conn.status == 200
      item = json_response(conn)
      assert item["amount"] == 750
      assert item["currency"] == "eur"
    end

    test "reads the amount of a price that only sets unit_amount_decimal", %{customer: customer, price: price} do
      decimal_price =
        request(:post, "/v1/prices", %{
          "currency" => "eur",
          "product" => price["product"],
          "unit_amount_decimal" => "750"
        })
        |> json_response()

      conn =
        request(:post, "/v1/invoiceitems", %{
          "customer" => customer["id"],
          "pricing" => %{"price" => decimal_price["id"]},
          "quantity" => "2"
        })

      assert conn.status == 200
      assert json_response(conn)["amount"] == 1500
    end

    test "returns 404 for an unknown price", %{customer: customer} do
      conn =
        request(:post, "/v1/invoiceitems", %{"customer" => customer["id"], "pricing" => %{"price" => "price_missing"}})

      assert conn.status == 404
      assert json_response(conn)["error"]["code"] == "resource_missing"
    end

    test "requires an amount when no price is given", %{customer: customer} do
      conn = request(:post, "/v1/invoiceitems", %{"customer" => customer["id"]})

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "amount"
    end

    test "requires a customer" do
      conn = request(:post, "/v1/invoiceitems", %{"amount" => "300", "currency" => "usd"})

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "customer"
    end
  end
end
