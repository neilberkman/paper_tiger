defmodule PaperTiger.ShapesTest do
  @moduledoc """
  Subscriptions, invoices and their line items carry the fields of Stripe's
  current API versions next to the older ones. See `PaperTiger.Shapes`.
  """

  use PaperTiger.RouterCase, async: true, encoding: :form

  alias PaperTiger.Store.Subscriptions

  setup :checkout_paper_tiger

  setup do
    customer = json_response(request(:post, "/v1/customers", %{"email" => "shapes@example.test", "name" => "Shape Co"}))
    product = json_response(request(:post, "/v1/products", %{"name" => "Shaped plan"}))

    price =
      request(:post, "/v1/prices", %{
        "currency" => "eur",
        "product" => product["id"],
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "1500"
      })
      |> json_response()

    subscription =
      request(:post, "/v1/subscriptions", %{
        "customer" => customer["id"],
        "default_payment_method" => "pm_card_visa",
        "items" => [%{"price" => price["id"], "quantity" => "2"}],
        "metadata" => %{"tenant" => "acme"}
      })
      |> json_response()

    %{customer: customer, price: price, product: product, subscription: subscription}
  end

  describe "a subscription" do
    test "carries its billing period on each item as well as at the top level", %{subscription: subscription} do
      assert [item] = subscription["items"]["data"]

      assert item["current_period_start"] == subscription["current_period_start"]
      assert item["current_period_end"] == subscription["current_period_end"]
      assert is_integer(item["current_period_end"])
      assert item["discounts"] == []
    end

    test "takes its currency from its items", %{subscription: subscription} do
      assert subscription["currency"] == "eur"
    end

    test "has the fields current API versions always return", %{subscription: subscription} do
      assert subscription["billing_mode"] == %{"type" => "classic"}
      assert subscription["billing_schedules"] == []
      assert subscription["discounts"] == []
      assert subscription["invoice_settings"]["issuer"] == %{"type" => "self"}
      assert subscription["default_tax_rates"] == []
      assert subscription["trial_settings"]["end_behavior"]["missing_payment_method"] == "create_invoice"
    end

    test "lists a coupon's discount under discounts and keeps the single discount", %{customer: customer, price: price} do
      coupon = json_response(request(:post, "/v1/coupons", %{"duration" => "forever", "percent_off" => "10"}))

      discounted =
        request(:post, "/v1/subscriptions", %{
          "coupon" => coupon["id"],
          "customer" => customer["id"],
          "default_payment_method" => "pm_card_visa",
          "items" => [%{"price" => price["id"]}]
        })
        |> json_response()

      assert %{"id" => discount_id} = discounted["discount"]
      assert discounted["discounts"] == [discount_id]
    end

    test "keeps the same shape when retrieved, listed, and in its events", %{subscription: subscription} do
      retrieved = json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}"))
      assert retrieved["currency"] == "eur"
      assert hd(retrieved["items"]["data"])["current_period_end"] == retrieved["current_period_end"]

      [listed] = json_response(request(:get, "/v1/subscriptions"))["data"]
      assert listed["billing_mode"] == %{"type" => "classic"}
      assert hd(listed["items"]["data"])["current_period_start"] == listed["current_period_start"]

      created = event("customer.subscription.created")["data"]["object"]
      assert created["currency"] == "eur"
      assert hd(created["items"]["data"])["current_period_end"] == created["current_period_end"]
    end
  end

  describe "a subscription item read on its own" do
    test "carries its subscription's billing period", %{subscription: subscription} do
      [item] = subscription["items"]["data"]

      retrieved = json_response(request(:get, "/v1/subscription_items/#{item["id"]}"))
      assert retrieved["current_period_start"] == subscription["current_period_start"]
      assert retrieved["current_period_end"] == subscription["current_period_end"]

      updated = json_response(request(:post, "/v1/subscription_items/#{item["id"]}", %{"quantity" => "3"}))
      assert updated["quantity"] == 3
      assert updated["current_period_end"] == subscription["current_period_end"]
    end

    test "is listed only for its own subscription", %{customer: customer, price: price, subscription: subscription} do
      other =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => "pm_card_visa",
          "items" => [%{"price" => price["id"]}]
        })
        |> json_response()

      listed = json_response(request(:get, "/v1/subscription_items", %{"subscription" => subscription["id"]}))

      assert Enum.map(listed["data"], & &1["id"]) == Enum.map(subscription["items"]["data"], & &1["id"])
      refute hd(other["items"]["data"])["id"] in Enum.map(listed["data"], & &1["id"])
      assert hd(listed["data"])["current_period_end"] == subscription["current_period_end"]
    end
  end

  describe "an invoice" do
    setup %{subscription: subscription} do
      %{invoice: json_response(request(:get, "/v1/invoices/#{subscription["latest_invoice"]}"))}
    end

    test "names its subscription under parent as well as at the top level", %{
      invoice: invoice,
      subscription: subscription
    } do
      assert invoice["subscription"] == subscription["id"]

      assert invoice["parent"] == %{
               "quote_details" => nil,
               "subscription_details" => %{"metadata" => %{"tenant" => "acme"}, "subscription" => subscription["id"]},
               "type" => "subscription_details"
             }
    end

    test "has no parent when it does not come from a subscription", %{customer: customer} do
      request(:post, "/v1/invoiceitems", %{"amount" => "700", "currency" => "eur", "customer" => customer["id"]})
      standalone = json_response(request(:post, "/v1/invoices", %{"customer" => customer["id"]}))

      assert standalone["parent"] == nil
      assert standalone["billing_reason"] == "manual"
      assert standalone["issuer"] == %{"type" => "self"}
    end

    test "snapshots the customer and has the fields current API versions always return", %{invoice: invoice} do
      assert invoice["customer_email"] == "shapes@example.test"
      assert invoice["customer_name"] == "Shape Co"
      assert invoice["issuer"] == %{"type" => "self"}
      assert invoice["discounts"] == []
      assert invoice["default_tax_rates"] == []
      assert invoice["total_taxes"] == []
      assert invoice["attempted"] == true
      assert invoice["attempt_count"] == 1
      assert invoice["amount_overpaid"] == 0
      assert invoice["starting_balance"] == 0
      assert invoice["subtotal_excluding_tax"] == 3000
      assert invoice["total_excluding_tax"] == 3000
      assert Map.has_key?(invoice["payment_settings"], "payment_method_types")
    end

    test "keeps the fields older API versions read", %{invoice: invoice} do
      assert invoice["paid"] == true
      assert String.starts_with?(invoice["payment_intent"], "pi_")
      assert String.starts_with?(invoice["charge"], "ch_")
    end

    test "carries the same shape in its events and in a list", %{invoice: invoice, subscription: subscription} do
      paid = event("invoice.paid")["data"]["object"]
      assert paid["id"] == invoice["id"]
      assert paid["parent"]["subscription_details"]["subscription"] == subscription["id"]
      assert paid["issuer"] == %{"type" => "self"}

      [listed] = json_response(request(:get, "/v1/invoices", %{"subscription" => subscription["id"]}))["data"]
      assert listed["parent"]["type"] == "subscription_details"
      assert length(listed["lines"]["data"]) == 1
    end
  end

  describe "an invoice line item" do
    setup %{subscription: subscription} do
      invoice = json_response(request(:get, "/v1/invoices/#{subscription["latest_invoice"]}"))
      %{invoice: invoice, line_item: hd(invoice["lines"]["data"])}
    end

    test "is a line_item that names its subscription item under parent", %{line_item: line, subscription: subscription} do
      [item] = subscription["items"]["data"]

      assert line["object"] == "line_item"
      assert line["parent"]["type"] == "subscription_item_details"
      assert line["parent"]["invoice_item_details"] == nil
      assert line["parent"]["subscription_item_details"]["subscription_item"] == item["id"]
      assert line["parent"]["subscription_item_details"]["subscription"] == subscription["id"]
      assert line["parent"]["subscription_item_details"]["proration"] == false
    end

    test "names its price under pricing as well as carrying the price object", %{
      line_item: line,
      price: price,
      product: product
    } do
      assert line["pricing"] == %{
               "price_details" => %{"price" => price["id"], "product" => product["id"]},
               "type" => "price_details",
               "unit_amount_decimal" => "1500"
             }

      assert line["price"]["id"] == price["id"]
    end

    test "has the amounts and lists current API versions always return", %{line_item: line} do
      assert line["amount"] == 3000
      assert line["subtotal"] == 3000
      assert line["quantity"] == 2
      assert line["discountable"] == true
      assert line["discounts"] == []
      assert line["taxes"] == []
    end

    test "has the same shape from the lines endpoint", %{invoice: invoice, line_item: line} do
      [listed] = json_response(request(:get, "/v1/invoices/#{invoice["id"]}/lines"))["data"]

      assert listed == line
    end

    test "names its invoice item under parent when it does not come from a subscription", %{customer: customer} do
      invoice = json_response(request(:post, "/v1/invoices", %{"customer" => customer["id"]}))

      item =
        request(:post, "/v1/invoiceitems", %{
          "amount" => "700",
          "currency" => "eur",
          "customer" => customer["id"],
          "invoice" => invoice["id"]
        })
        |> json_response()

      assert [line] = json_response(request(:get, "/v1/invoices/#{invoice["id"]}/lines"))["data"]

      assert line["id"] == item["id"]
      assert line["object"] == "line_item"
      assert line["subtotal"] == 700

      assert line["parent"] == %{
               "invoice_item_details" => %{
                 "invoice_item" => item["id"],
                 "proration" => false,
                 "proration_details" => %{"credited_items" => nil},
                 "subscription" => nil
               },
               "subscription_item_details" => nil,
               "type" => "invoice_item_details"
             }
    end
  end

  describe "an upcoming invoice" do
    test "carries the same fields, though it is never stored", %{price: price, subscription: subscription} do
      conn = request(:get, "/v1/invoices/upcoming", %{"subscription" => subscription["id"]})

      assert conn.status == 200
      upcoming = json_response(conn)
      assert upcoming["parent"]["subscription_details"]["subscription"] == subscription["id"]
      assert upcoming["issuer"] == %{"type" => "self"}
      assert upcoming["discounts"] == []

      assert [line] = upcoming["lines"]["data"]
      assert line["object"] == "line_item"
      assert line["subtotal"] == line["amount"]
      assert line["pricing"]["price_details"]["price"] == price["id"]

      # It bills the subscription's item, for the period after the current one.
      [item] = subscription["items"]["data"]
      assert line["parent"]["type"] == "subscription_item_details"
      assert line["parent"]["subscription_item_details"]["subscription_item"] == item["id"]
      assert line["parent"]["subscription_item_details"]["subscription"] == subscription["id"]
      assert line["period"]["start"] == subscription["current_period_end"]
      assert line["period"]["end"] > line["period"]["start"]
    end
  end

  describe "a proration line" do
    test "is not discountable", %{price: price, subscription: subscription} do
      conn =
        request(:post, "/v1/subscriptions/#{subscription["id"]}", %{
          "items" => [%{"id" => hd(subscription["items"]["data"])["id"], "price" => price["id"], "quantity" => "5"}],
          "proration_behavior" => "always_invoice"
        })

      assert conn.status == 200
      invoice = json_response(request(:get, "/v1/invoices/#{json_response(conn)["latest_invoice"]}"))

      assert invoice["lines"]["data"] != []

      for line <- invoice["lines"]["data"] do
        assert line["proration"] == true
        assert line["discountable"] == false
      end
    end
  end

  describe "what the stores hold" do
    test "a subscription's currency is its items', not the fallback", %{subscription: subscription} do
      assert {:ok, stored} = Subscriptions.get(subscription["id"])
      assert stored.currency == "eur"
    end
  end

  describe "PaperTiger.Shapes.subscription/1" do
    alias PaperTiger.Shapes

    test "lists the legacy discount's id" do
      shaped = Shapes.subscription(%{discount: %{id: "di_1"}, id: "sub_unstored"})

      assert shaped.discounts == ["di_1"]
    end

    test "keeps discounts a handler wrote when there is no legacy discount" do
      phase_discounts = [%{coupon: "SPRING"}]
      shaped = Shapes.subscription(%{discount: nil, discounts: phase_discounts, id: "sub_unstored"})

      assert shaped.discounts == phase_discounts
      assert Shapes.subscription(shaped).discounts == phase_discounts
    end

    test "drops an id left behind once the legacy discount is gone" do
      shaped = Shapes.subscription(%{discount: %{id: "di_1"}, id: "sub_unstored"})

      assert Shapes.subscription(%{shaped | discount: nil}).discounts == []
    end
  end

  describe "every field the spec marks always present" do
    alias PaperTiger.Shapes

    # The `required` lists of the 2026-12-16.endive OpenAPI spec.
    @invoice_fields ~w(amount_due amount_overpaid amount_paid amount_paid_off_stripe amount_remaining amount_shipping
                       attempt_count attempted auto_advance automatic_tax collection_method created currency customer
                       default_tax_rates discounts id issuer lines livemode object payment_settings period_end
                       period_start post_payment_credit_notes_amount pre_payment_credit_notes_amount starting_balance
                       status_transitions subtotal total)
    @line_item_fields ~w(amount currency discountable discounts id livemode metadata object period subtotal)
    @subscription_fields ~w(automatic_tax billing_cycle_anchor billing_mode billing_schedules cancel_at_period_end
                            collection_method created currency customer discounts id invoice_settings items livemode
                            metadata object start_date status)
    @subscription_item_fields ~w(created current_period_end current_period_start discounts id metadata object price
                                 subscription)

    test "is on a subscription and its items", %{subscription: subscription} do
      assert @subscription_fields -- Map.keys(subscription) == []
      assert @subscription_item_fields -- Map.keys(hd(subscription["items"]["data"])) == []
    end

    test "is on an invoice and its lines, however the invoice came about", %{
      customer: customer,
      subscription: subscription
    } do
      first = json_response(request(:get, "/v1/invoices/#{subscription["latest_invoice"]}"))

      standalone =
        request(:post, "/v1/invoices", %{"customer" => customer["id"]})
        |> json_response()
        |> then(&request(:post, "/v1/invoices/#{&1["id"]}/finalize", %{}))
        |> json_response()

      upcoming = json_response(request(:get, "/v1/invoices/upcoming", %{"subscription" => subscription["id"]}))

      for invoice <- [first, standalone, upcoming] do
        assert @invoice_fields -- Map.keys(invoice) == []

        for line <- invoice["lines"]["data"] do
          assert @line_item_fields -- Map.keys(line) == []
        end
      end
    end

    test "is on the sparsest invoice and line a builder can write" do
      # What every builder sets itself: the shape does not invent an amount, a
      # time, a currency or a customer.
      invoice =
        Shapes.invoice(%{
          amount_due: 0,
          amount_paid: 0,
          amount_remaining: 0,
          created: 1_800_000_000,
          currency: "usd",
          customer: nil,
          id: "in_sparse",
          object: "invoice",
          subtotal: 0,
          total: 0
        })

      line = Shapes.line_item(%{amount: 100, currency: "usd", id: "ii_sparse"})

      assert Enum.map(@invoice_fields, &String.to_atom/1) -- Map.keys(invoice) == []
      assert Enum.map(@line_item_fields, &String.to_atom/1) -- Map.keys(line) == []
      assert invoice.period_start == 1_800_000_000
      assert invoice.lines.data == []
    end
  end

  defp event(type) do
    request(:get, "/v1/events", %{"limit" => "100"})
    |> json_response()
    |> Map.fetch!("data")
    |> Enum.find(&(&1["type"] == type))
  end
end
