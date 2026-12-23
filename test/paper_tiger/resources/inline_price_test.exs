defmodule PaperTiger.Resources.InlinePriceTest do
  @moduledoc """
  `product_data` on price creation and `price_data` on subscription items:
  both define an object in the request in place of referencing an existing one.
  """

  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  describe "POST /v1/prices with product_data" do
    test "creates the product in the same request" do
      conn =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product_data" => %{"metadata" => %{"sku" => "gold"}, "name" => "Gold plan"},
          "unit_amount" => "4900"
        })

      assert conn.status == 200
      price = json_response(conn)
      assert String.starts_with?(price["product"], "prod_")
      refute Map.has_key?(price, "product_data")

      product = json_response(request(:get, "/v1/products/#{price["product"]}"))
      assert product["name"] == "Gold plan"
      assert product["metadata"] == %{"sku" => "gold"}
    end

    test "requires product_data[name]" do
      conn =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product_data" => %{"metadata" => %{"sku" => "gold"}},
          "unit_amount" => "4900"
        })

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "product_data[name]"
      assert json_response(request(:get, "/v1/products"))["data"] == []
    end

    test "requires product or product_data" do
      conn = request(:post, "/v1/prices", %{"currency" => "usd", "unit_amount" => "4900"})

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "product"
    end
  end

  describe "POST /v1/subscriptions with items[][price_data]" do
    setup :create_customer_and_product

    test "creates the subscription on a price defined in the request", %{customer: customer, product: product} do
      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data(product, "700"), "quantity" => "2"}]
        })

      assert conn.status == 200
      assert [item] = json_response(conn)["items"]["data"]
      assert item["quantity"] == 2
      assert item["price"]["unit_amount"] == 700
      assert item["price"]["currency"] == "usd"
      assert item["price"]["product"] == product["id"]
      assert item["price"]["recurring"]["interval"] == "month"

      # Stripe archives prices created this way.
      price = json_response(request(:get, "/v1/prices/#{item["price"]["id"]}"))
      assert price["active"] == false
      assert price["type"] == "recurring"
    end

    test "bills the first invoice from the inline price", %{customer: customer, product: product} do
      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data(product, "700"), "quantity" => "2"}],
          "payment_behavior" => "default_incomplete"
        })

      assert conn.status == 200
      invoice = json_response(request(:get, "/v1/invoices/#{json_response(conn)["latest_invoice"]}"))
      assert invoice["amount_due"] == 1400
    end

    test "emits price.created for the inline price", %{customer: customer, product: product} do
      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data(product, "700")}]
        })

      [item] = json_response(conn)["items"]["data"]

      assert item["price"]["id"] in created_price_ids()
    end

    test "accepts unit_amount_decimal in place of unit_amount", %{customer: customer, product: product} do
      price_data = product |> price_data("0") |> Map.delete("unit_amount") |> Map.put("unit_amount_decimal", "1250")

      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data}]
        })

      assert conn.status == 200
      assert [%{"price" => %{"unit_amount" => 1250}}] = json_response(conn)["items"]["data"]
    end

    test "names the missing price_data field and creates nothing", %{customer: customer, product: product} do
      for field <- ~w(currency product recurring unit_amount) do
        conn =
          request(:post, "/v1/subscriptions", %{
            "customer" => customer["id"],
            "items" => [%{"price_data" => Map.delete(price_data(product, "700"), field)}]
          })

        assert conn.status == 400
        assert json_response(conn)["error"]["param"] == "items[0][price_data][#{field}]"
      end

      assert json_response(request(:get, "/v1/subscriptions"))["data"] == []
      assert json_response(request(:get, "/v1/prices"))["data"] == []
    end

    test "requires an interval inside price_data[recurring]", %{customer: customer, product: product} do
      price_data = Map.put(price_data(product, "700"), "recurring", %{"interval_count" => "3"})

      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data}]
        })

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "items[0][price_data][recurring][interval]"
      assert json_response(request(:get, "/v1/prices"))["data"] == []
    end

    test "returns 404 for a price_data product that does not exist", %{customer: customer, product: product} do
      price_data = Map.put(price_data(product, "700"), "product", "prod_missing")

      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data}]
        })

      assert conn.status == 404
      assert json_response(conn)["error"]["param"] == "items[0][price_data][product]"
      assert json_response(conn)["error"]["message"] == "No such product: 'prod_missing'"
      assert json_response(request(:get, "/v1/prices"))["data"] == []
    end

    test "rejects an interval Stripe does not offer", %{customer: customer, product: product} do
      price_data = Map.put(price_data(product, "700"), "recurring", %{"interval" => "fortnight"})

      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data}]
        })

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "items[0][price_data][recurring][interval]"
      assert json_response(request(:get, "/v1/prices"))["data"] == []
    end

    test "rejects a unit_amount that is not an integer", %{customer: customer, product: product} do
      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data(product, "garbage")}]
        })

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "items[0][price_data][unit_amount]"
      assert json_response(conn)["error"]["message"] == "Invalid integer: garbage"
      assert json_response(request(:get, "/v1/prices"))["data"] == []
    end

    test "requires price or price_data on each item", %{customer: customer} do
      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"quantity" => "1"}]
        })

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "items[0][price]"
    end

    test "a later invalid item leaves no inline price behind", %{customer: customer, product: product} do
      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price_data" => price_data(product, "700")}, %{"price" => "price_missing"}]
        })

      assert conn.status == 404
      assert json_response(conn)["error"]["param"] == "items[1][price]"
      assert json_response(request(:get, "/v1/prices"))["data"] == []
      assert created_price_ids() == []
    end
  end

  describe "POST /v1/subscriptions/:id with items[][price_data]" do
    setup :create_customer_and_product

    setup %{customer: customer, product: product} do
      price =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "1000"
        })
        |> json_response()

      subscription =
        request(:post, "/v1/subscriptions", %{"customer" => customer["id"], "items" => [%{"price" => price["id"]}]})
        |> json_response()

      %{price: price, subscription: subscription}
    end

    test "adds an item on a price defined in the request", %{product: product, subscription: subscription} do
      conn =
        request(:post, "/v1/subscriptions/#{subscription["id"]}", %{
          "items" => [%{"price_data" => price_data(product, "300")}]
        })

      assert conn.status == 200
      amounts = conn |> json_response() |> get_in(["items", "data"]) |> Enum.map(& &1["price"]["unit_amount"])
      assert Enum.sort(amounts) == [300, 1000]
    end

    test "a refused update leaves no inline price behind", %{price: price, product: product, subscription: subscription} do
      conn =
        request(:post, "/v1/subscriptions/#{subscription["id"]}", %{
          "items" => [%{"price_data" => price_data(product, "300")}, %{"price" => "price_missing"}]
        })

      assert conn.status == 404
      assert Enum.map(json_response(request(:get, "/v1/prices"))["data"], & &1["id"]) == [price["id"]]
      assert created_price_ids() == [price["id"]]
    end
  end

  describe "POST /v1/subscriptions/:id with items[][price_data] and another malformed param" do
    setup :create_customer_and_product

    test "leaves no inline price behind", %{customer: customer, product: product} do
      price =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "1000"
        })
        |> json_response()

      subscription =
        request(:post, "/v1/subscriptions", %{"customer" => customer["id"], "items" => [%{"price" => price["id"]}]})
        |> json_response()

      # A trial_end that is not a timestamp makes the update fail outside the
      # item handling. However it fails, the inline price must not survive it.
      outcome =
        try do
          request(:post, "/v1/subscriptions/#{subscription["id"]}", %{
            "items" => [%{"price_data" => price_data(product, "300")}],
            "trial_end" => "not-a-timestamp"
          }).status
        rescue
          _error -> :raised
        end

      refute outcome == 200
      assert Enum.map(json_response(request(:get, "/v1/prices"))["data"], & &1["id"]) == [price["id"]]
      assert json_response(request(:get, "/v1/plans"))["data"] |> Enum.map(& &1["id"]) == [price["id"]]
    end
  end

  defp create_customer_and_product(_context) do
    customer = json_response(request(:post, "/v1/customers", %{"email" => "inline@example.test"}))
    product = json_response(request(:post, "/v1/products", %{"name" => "Inline plan"}))

    %{customer: customer, product: product}
  end

  defp price_data(product, unit_amount) do
    %{
      "currency" => "usd",
      "product" => product["id"],
      "recurring" => %{"interval" => "month"},
      "unit_amount" => unit_amount
    }
  end

  defp created_price_ids do
    request(:get, "/v1/events", %{"limit" => "100"})
    |> json_response()
    |> Map.fetch!("data")
    |> Enum.filter(&(&1["type"] == "price.created"))
    |> Enum.map(& &1["data"]["object"]["id"])
  end
end
