defmodule PaperTiger.Resources.SubscriptionTest do
  @moduledoc """
  End-to-end tests for Subscription resource with full billing flow.

  Tests complete subscription lifecycle:
  1. Setup: Create customer, product, price
  2. POST /v1/subscriptions - Create subscription
  3. GET /v1/subscriptions/:id - Retrieve subscription
  4. POST /v1/subscriptions/:id - Update subscription
  5. DELETE /v1/subscriptions/:id - Cancel subscription
  6. GET /v1/subscriptions - List subscriptions
  """

  use PaperTiger.RouterCase, async: true, encoding: :form

  alias PaperTiger.Store.Invoices

  setup_all do
    # PaperTiger is auto-started by the test suite, just return :ok
    :ok
  end

  setup :checkout_paper_tiger

  defp create_test_subscription(customer_id, price_id) do
    conn =
      request(:post, "/v1/subscriptions", %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      })

    assert conn.status == 200
    json_response(conn)
  end

  # Gives the customer a default payment method. A subscription created for a
  # customer with nothing to charge starts incomplete, with its first invoice
  # open; with a payment method the invoice is paid and it starts active.
  defp make_chargeable(customer_id) do
    payment_method = create_attached_payment_method(customer_id)

    conn =
      request(:post, "/v1/customers/#{customer_id}", %{
        "invoice_settings" => %{"default_payment_method" => payment_method["id"]}
      })

    assert conn.status == 200
    customer_id
  end

  defp create_attached_payment_method(customer_id) do
    create_conn =
      request(:post, "/v1/payment_methods", %{
        "card" => %{"brand" => "visa", "exp_month" => 12, "exp_year" => 2030, "last4" => "4242"},
        "type" => "card"
      })

    assert create_conn.status == 200
    payment_method = json_response(create_conn)

    attach_conn =
      request(:post, "/v1/payment_methods/#{payment_method["id"]}/attach", %{
        "customer" => customer_id
      })

    assert attach_conn.status == 200
    payment_method
  end

  defp create_chargeable_source(customer_id) do
    conn =
      request(:post, "/v1/sources", %{
        "customer" => customer_id,
        "status" => "chargeable",
        "type" => "card"
      })

    assert conn.status == 200
    json_response(conn)
  end

  describe "Subscription Setup" do
    test "create customer successfully" do
      conn = request(:post, "/v1/customers", %{"email" => "john@example.com"})

      assert conn.status == 200
      body = json_response(conn)
      assert body["object"] == "customer"
      assert body["email"] == "john@example.com"
      assert String.starts_with?(body["id"], "cus_")
    end

    test "create product successfully" do
      conn = request(:post, "/v1/products", %{"name" => "Premium Plan"})

      assert conn.status == 200
      body = json_response(conn)
      assert body["object"] == "product"
      assert body["name"] == "Premium Plan"
      assert body["active"] == true
      assert String.starts_with?(body["id"], "prod_")
    end

    test "create price successfully" do
      # First create a product
      product_conn = request(:post, "/v1/products", %{"name" => "Premium Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      # Create a price for the product
      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "2000"
      }

      conn = request(:post, "/v1/prices", price_params)

      assert conn.status == 200
      body = json_response(conn)
      assert body["object"] == "price"
      assert body["product"] == product_id
      assert body["unit_amount"] == 2000
      assert body["currency"] == "usd"
      assert String.starts_with?(body["id"], "price_")
    end
  end

  describe "POST /v1/subscriptions - Create subscription" do
    setup do
      # Create customer
      customer_conn = request(:post, "/v1/customers", %{"email" => "john@example.com"})
      customer = json_response(customer_conn)
      customer_id = customer["id"]
      make_chargeable(customer_id)

      # Create product
      product_conn = request(:post, "/v1/products", %{"name" => "Premium Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      # Create price
      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "2000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      {:ok, customer_id: customer_id, product_id: product_id, price_id: price_id}
    end

    test "creates subscription with customer and items", %{
      customer_id: customer_id,
      price_id: price_id
    } do
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 200
      body = json_response(conn)

      assert body["object"] == "subscription"
      assert body["customer"] == customer_id
      assert body["status"] == "active"
      assert String.starts_with?(body["id"], "sub_")
      assert is_list(body["items"]["data"])
      assert length(body["items"]["data"]) == 1

      # Verify subscription item
      item = Enum.at(body["items"]["data"], 0)
      assert item["quantity"] == 1
      assert String.starts_with?(item["id"], "si_")

      # Verify price is embedded as full object (matches real Stripe API)
      assert is_map(item["price"])
      assert item["price"]["id"] == price_id
      assert item["price"]["object"] == "price"
    end

    test "creates subscription with trial period", %{customer_id: customer_id, price_id: price_id} do
      trial_days = 14

      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}],
        "trial_period_days" => trial_days
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 200
      body = json_response(conn)

      assert body["status"] == "trialing"
      assert body["trial_start"] != nil
      assert body["trial_end"] != nil

      # Trial end should be trial_days * 86400 seconds after creation
      trial_duration = body["trial_end"] - body["trial_start"]
      expected_duration = trial_days * 86_400
      # Allow small variation
      assert abs(trial_duration - expected_duration) < 10
    end

    test "creates subscription with metadata", %{customer_id: customer_id, price_id: price_id} do
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}],
        "metadata" => %{"order_id" => "12345", "team" => "acme"}
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 200
      body = json_response(conn)

      assert body["metadata"]["order_id"] == "12345"
      assert body["metadata"]["team"] == "acme"
    end

    test "verifies subscription period dates", %{customer_id: customer_id, price_id: price_id} do
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 200
      body = json_response(conn)

      assert body["current_period_start"] != nil
      assert body["current_period_end"] != nil
      # Period should be approximately 30 days
      period_duration = body["current_period_end"] - body["current_period_start"]
      expected_duration = 30 * 86_400
      assert abs(period_duration - expected_duration) < 10
    end

    test "creates subscription with multiple items", %{
      customer_id: customer_id,
      price_id: price_id
    } do
      # Create another product and price
      product_conn = request(:post, "/v1/products", %{"name" => "Add-on"})
      product = json_response(product_conn)
      addon_product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => addon_product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "500"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      addon_price = json_response(price_conn)
      addon_price_id = addon_price["id"]

      # Create subscription with two items
      subscription_params = %{
        "customer" => customer_id,
        "items" => [
          %{"price" => price_id, "quantity" => "1"},
          %{"price" => addon_price_id, "quantity" => "2"}
        ]
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 200
      body = json_response(conn)

      assert length(body["items"]["data"]) == 2

      # Verify first item
      item1 = Enum.at(body["items"]["data"], 0)
      assert is_map(item1["price"])
      assert item1["price"]["id"] == price_id
      assert item1["quantity"] == 1

      # Verify second item
      item2 = Enum.at(body["items"]["data"], 1)
      assert is_map(item2["price"])
      assert item2["price"]["id"] == addon_price_id
      assert item2["quantity"] == 2
    end

    test "fails without customer ID", %{price_id: price_id} do
      subscription_params = %{
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 400
      body = json_response(conn)
      assert body["error"]["type"] == "invalid_request_error"
      assert String.contains?(body["error"]["message"], "customer")
    end

    test "fails without items", %{customer_id: customer_id} do
      subscription_params = %{
        "customer" => customer_id
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 400
      body = json_response(conn)
      assert body["error"]["type"] == "invalid_request_error"
      assert String.contains?(body["error"]["message"], "items")
    end

    test "subscription item price contains full price object from store", %{
      customer_id: customer_id,
      price_id: price_id,
      product_id: product_id
    } do
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      assert conn.status == 200
      body = json_response(conn)

      item = Enum.at(body["items"]["data"], 0)
      price = item["price"]

      # Verify full price object structure (fetched from store)
      assert is_map(price)
      assert price["id"] == price_id
      assert price["object"] == "price"
      assert price["currency"] == "usd"
      assert price["unit_amount"] == 2000
      assert price["product"] == product_id
      assert is_map(price["recurring"])
      assert price["recurring"]["interval"] == "month"
    end

    test "returns error for unknown price ID", %{
      customer_id: customer_id
    } do
      # Use a price ID that doesn't exist in the store
      unknown_price_id = "price_unknown_test_123"

      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => unknown_price_id, "quantity" => "1"}]
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      # Should return 404 with resource_missing error (matching real Stripe behavior)
      assert conn.status == 404
      body = json_response(conn)

      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["code"] == "resource_missing"
      assert body["error"]["message"] == "No such price: '#{unknown_price_id}'"
      assert body["error"]["param"] == "items[0][price]"
    end

    test "returns error for unknown customer ID", %{price_id: price_id} do
      unknown_customer_id = "cus_unknown_test_123"

      subscription_params = %{
        "customer" => unknown_customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      conn = request(:post, "/v1/subscriptions", subscription_params)

      # Should return 404 with resource_missing error (matching real Stripe behavior)
      assert conn.status == 404
      body = json_response(conn)

      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["code"] == "resource_missing"
      assert body["error"]["message"] == "No such customer: '#{unknown_customer_id}'"
      assert body["error"]["param"] == "id"
    end
  end

  describe "GET /v1/subscriptions/:id - Retrieve subscription" do
    setup do
      # Create customer, product, and price
      customer_conn = request(:post, "/v1/customers", %{"email" => "john@example.com"})
      customer = json_response(customer_conn)
      customer_id = customer["id"]
      make_chargeable(customer_id)

      product_conn = request(:post, "/v1/products", %{"name" => "Premium Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "2000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      # Create subscription
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "2"}]
      }

      sub_conn = request(:post, "/v1/subscriptions", subscription_params)
      subscription = json_response(sub_conn)
      subscription_id = subscription["id"]

      {:ok, customer_id: customer_id, product_id: product_id, price_id: price_id, subscription_id: subscription_id}
    end

    test "retrieves subscription by ID", %{
      customer_id: customer_id,
      subscription_id: subscription_id
    } do
      conn = request(:get, "/v1/subscriptions/#{subscription_id}", %{})

      assert conn.status == 200
      body = json_response(conn)

      assert body["id"] == subscription_id
      assert body["customer"] == customer_id
      assert body["object"] == "subscription"
      assert body["status"] == "active"
    end

    test "includes subscription items in response", %{subscription_id: subscription_id} do
      conn = request(:get, "/v1/subscriptions/#{subscription_id}", %{})

      assert conn.status == 200
      body = json_response(conn)

      assert is_map(body["items"])
      assert is_list(body["items"]["data"])
      assert length(body["items"]["data"]) == 1

      item = Enum.at(body["items"]["data"], 0)
      assert item["object"] == "subscription_item"
      assert item["quantity"] == 2
    end

    test "returns 404 for non-existent subscription" do
      conn = request(:get, "/v1/subscriptions/sub_nonexistent", %{})

      assert conn.status == 404
      body = json_response(conn)
      assert body["error"]["type"] == "invalid_request_error"
      assert String.contains?(body["error"]["message"], "sub_nonexistent")
    end

    test "expands customer field", %{customer_id: customer_id, subscription_id: subscription_id} do
      conn =
        request(:get, "/v1/subscriptions/#{subscription_id}", %{
          "expand" => ["customer"]
        })

      assert conn.status == 200
      body = json_response(conn)

      # When expanded, customer should be an object instead of just ID
      customer = body["customer"]

      if is_map(customer) do
        assert customer["id"] == customer_id
        assert customer["object"] == "customer"
      else
        # If not expanded, it should still be the ID (implementation detail)
        assert customer == customer_id
      end
    end

    test "expands nested fields through lists (items.data.price.product)", %{
      subscription_id: subscription_id
    } do
      conn =
        request(:get, "/v1/subscriptions/#{subscription_id}", %{
          "expand" => ["items.data.price.product"]
        })

      assert conn.status == 200
      body = json_response(conn)

      # items.data should be a list of subscription items
      items = body["items"]["data"]
      assert is_list(items)
      assert not Enum.empty?(items)

      item = hd(items)
      # price should be expanded to a map
      assert is_map(item["price"])
      assert item["price"]["object"] == "price"

      # product should be expanded to a map (traversed through the list)
      product = item["price"]["product"]
      assert is_map(product)
      assert product["object"] == "product"
    end
  end

  describe "POST /v1/subscriptions/:id - Update subscription" do
    setup do
      # Create all necessary resources
      customer_conn = request(:post, "/v1/customers", %{"email" => "john@example.com"})
      customer = json_response(customer_conn)
      customer_id = customer["id"]
      make_chargeable(customer_id)

      product_conn = request(:post, "/v1/products", %{"name" => "Premium Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "2000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      # Create subscription
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      sub_conn = request(:post, "/v1/subscriptions", subscription_params)
      subscription = json_response(sub_conn)
      subscription_id = subscription["id"]

      {:ok, customer_id: customer_id, product_id: product_id, price_id: price_id, subscription_id: subscription_id}
    end

    test "updates subscription metadata", %{subscription_id: subscription_id} do
      update_params = %{
        "metadata" => %{"tier" => "premium", "updated_at" => "2024-01-01"}
      }

      conn = request(:post, "/v1/subscriptions/#{subscription_id}", update_params)

      assert conn.status == 200
      body = json_response(conn)

      assert body["metadata"]["updated_at"] == "2024-01-01"
      assert body["metadata"]["tier"] == "premium"
    end

    test "metadata update merges keys instead of replacing", %{subscription_id: subscription_id} do
      # Set initial metadata
      request(:post, "/v1/subscriptions/#{subscription_id}", %{
        "metadata" => %{"practice_id" => "abc123", "team" => "acme"}
      })

      # Update only one key — the other should survive
      conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "metadata" => %{"team" => "beta"}
        })

      body = json_response(conn)
      assert body["metadata"]["practice_id"] == "abc123"
      assert body["metadata"]["team"] == "beta"
    end

    test "metadata update with empty string deletes the key", %{subscription_id: subscription_id} do
      # Set initial metadata
      request(:post, "/v1/subscriptions/#{subscription_id}", %{
        "metadata" => %{"practice_id" => "abc123", "team" => "acme"}
      })

      # Setting a key to "" should remove it (Stripe behavior)
      conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "metadata" => %{"practice_id" => ""}
        })

      body = json_response(conn)
      refute Map.has_key?(body["metadata"], "practice_id")
      assert body["metadata"]["team"] == "acme"
    end

    test "updates cancel_at_period_end flag", %{subscription_id: subscription_id} do
      update_params = %{
        "cancel_at_period_end" => true
      }

      conn = request(:post, "/v1/subscriptions/#{subscription_id}", update_params)

      assert conn.status == 200
      body = json_response(conn)

      assert body["cancel_at_period_end"] == true
      # Should still be active until period end
      assert body["status"] == "active"
    end

    test "id-less items add new subscription items", %{price_id: price_id, subscription_id: subscription_id} do
      # Create another price for the new item
      product_conn = request(:post, "/v1/products", %{"name" => "Add-on"})
      product = json_response(product_conn)
      addon_product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => addon_product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "500"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      addon_price = json_response(price_conn)
      addon_price_id = addon_price["id"]

      # Update subscription with new items
      update_params = %{
        "items" => [
          %{"price" => price_id, "quantity" => "2"},
          %{"price" => addon_price_id, "quantity" => "1"}
        ]
      }

      conn = request(:post, "/v1/subscriptions/#{subscription_id}", update_params)

      assert conn.status == 200
      body = json_response(conn)

      assert length(body["items"]["data"]) == 3

      same_price_quantities =
        body["items"]["data"]
        |> Enum.filter(&(&1["price"]["id"] == price_id))
        |> Enum.map(& &1["quantity"])
        |> Enum.sort()

      assert same_price_quantities == [1, 2]

      addon_item = Enum.find(body["items"]["data"], &(&1["price"]["id"] == addon_price_id))
      assert addon_item["quantity"] == 1
    end

    test "an item ID updates the existing subscription item", %{
      subscription_id: subscription_id
    } do
      retrieve_conn = request(:get, "/v1/subscriptions/#{subscription_id}", %{})
      [existing_item] = json_response(retrieve_conn)["items"]["data"]

      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [%{"id" => existing_item["id"], "quantity" => "4"}]
        })

      assert update_conn.status == 200
      [updated_item] = json_response(update_conn)["items"]["data"]
      assert updated_item["id"] == existing_item["id"]
      assert updated_item["quantity"] == 4
    end

    test "applies mixed item deltas and preserves the order of additions", %{
      price_id: price_id,
      subscription_id: subscription_id
    } do
      seed_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [
            %{"price" => price_id, "quantity" => "2"},
            %{"price" => price_id, "quantity" => "3"}
          ]
        })

      assert seed_conn.status == 200
      seed_items = json_response(seed_conn)["items"]["data"]
      updated_item = Enum.find(seed_items, &(&1["quantity"] == 1))
      unchanged_item = Enum.find(seed_items, &(&1["quantity"] == 2))
      deleted_item = Enum.find(seed_items, &(&1["quantity"] == 3))

      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [
            %{"id" => updated_item["id"], "quantity" => "4"},
            %{"id" => unchanged_item["id"], "quantity" => "2"},
            %{"deleted" => "true", "id" => deleted_item["id"]},
            %{"price" => price_id, "quantity" => "5"},
            %{"price" => price_id, "quantity" => "6"}
          ]
        })

      assert update_conn.status == 200
      final_items = json_response(update_conn)["items"]["data"]
      final_by_id = Map.new(final_items, &{&1["id"], &1})

      assert final_by_id[updated_item["id"]]["quantity"] == 4

      assert Map.take(final_by_id[unchanged_item["id"]], ["created", "id", "quantity"]) ==
               Map.take(unchanged_item, ["created", "id", "quantity"])

      refute Map.has_key?(final_by_id, deleted_item["id"])
      assert final_items |> Enum.take(-2) |> Enum.map(& &1["quantity"]) == [5, 6]
    end

    test "rejects a foreign item update before applying any mutations", %{
      customer_id: customer_id,
      price_id: price_id,
      subscription_id: subscription_id
    } do
      other_subscription = create_test_subscription(customer_id, price_id)
      [foreign_item] = other_subscription["items"]["data"]

      target_conn = request(:get, "/v1/subscriptions/#{subscription_id}", %{})
      [target_item] = json_response(target_conn)["items"]["data"]

      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [
            %{"id" => target_item["id"], "quantity" => "2"},
            %{"id" => foreign_item["id"], "quantity" => "9"}
          ],
          "metadata" => %{"must_not_persist" => "true"}
        })

      assert update_conn.status == 400
      error = json_response(update_conn)["error"]
      assert error["type"] == "invalid_request_error"
      assert error["param"] == "items[1][id]"

      target_after = request(:get, "/v1/subscriptions/#{subscription_id}", %{}) |> json_response()
      [target_item_after] = target_after["items"]["data"]
      assert target_item_after["quantity"] == 1
      refute Map.has_key?(target_after["metadata"], "must_not_persist")

      other_after = request(:get, "/v1/subscriptions/#{other_subscription["id"]}", %{}) |> json_response()
      [foreign_item_after] = other_after["items"]["data"]
      assert foreign_item_after["id"] == foreign_item["id"]
      assert foreign_item_after["quantity"] == 1
      assert foreign_item_after["subscription"] == other_subscription["id"]
    end

    test "rejects deletion of an item owned by another subscription", %{
      customer_id: customer_id,
      price_id: price_id,
      subscription_id: subscription_id
    } do
      other_subscription = create_test_subscription(customer_id, price_id)
      [foreign_item] = other_subscription["items"]["data"]

      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [%{"deleted" => "true", "id" => foreign_item["id"]}]
        })

      assert update_conn.status == 400
      assert json_response(update_conn)["error"]["param"] == "items[0][id]"

      target_after = request(:get, "/v1/subscriptions/#{subscription_id}", %{}) |> json_response()
      assert length(target_after["items"]["data"]) == 1

      other_after = request(:get, "/v1/subscriptions/#{other_subscription["id"]}", %{}) |> json_response()
      assert Enum.map(other_after["items"]["data"], & &1["id"]) == [foreign_item["id"]]
    end

    test "rejects an unknown subscription item ID without mutation", %{
      subscription_id: subscription_id
    } do
      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [%{"id" => "si_missing", "quantity" => "2"}],
          "metadata" => %{"must_not_persist" => "true"}
        })

      assert update_conn.status == 400
      assert json_response(update_conn)["error"]["param"] == "items[0][id]"

      subscription = request(:get, "/v1/subscriptions/#{subscription_id}", %{}) |> json_response()
      [item] = subscription["items"]["data"]
      assert item["quantity"] == 1
      refute Map.has_key?(subscription["metadata"], "must_not_persist")
    end

    test "rejects duplicate item IDs before mutation", %{subscription_id: subscription_id} do
      retrieve_conn = request(:get, "/v1/subscriptions/#{subscription_id}", %{})
      [existing_item] = json_response(retrieve_conn)["items"]["data"]

      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [
            %{"id" => existing_item["id"], "quantity" => "2"},
            %{"id" => existing_item["id"], "quantity" => "3"}
          ]
        })

      assert update_conn.status == 400
      assert json_response(update_conn)["error"]["param"] == "items[1][id]"

      subscription = request(:get, "/v1/subscriptions/#{subscription_id}", %{}) |> json_response()
      [item] = subscription["items"]["data"]
      assert item["quantity"] == 1
    end

    test "rejects an unknown item price before mutation", %{subscription_id: subscription_id} do
      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [%{"price" => "price_missing", "quantity" => "2"}],
          "metadata" => %{"must_not_persist" => "true"}
        })

      assert update_conn.status == 404
      error = json_response(update_conn)["error"]
      assert error["code"] == "resource_missing"
      assert error["param"] == "items[0][price]"

      subscription = request(:get, "/v1/subscriptions/#{subscription_id}", %{}) |> json_response()
      assert length(subscription["items"]["data"]) == 1
      refute Map.has_key?(subscription["metadata"], "must_not_persist")
    end

    test "requires an item ID for deletion", %{subscription_id: subscription_id} do
      update_conn =
        request(:post, "/v1/subscriptions/#{subscription_id}", %{
          "items" => [%{"deleted" => "true"}]
        })

      assert update_conn.status == 400
      assert json_response(update_conn)["error"]["param"] == "items[0][id]"

      subscription = request(:get, "/v1/subscriptions/#{subscription_id}", %{}) |> json_response()
      assert length(subscription["items"]["data"]) == 1
    end

    test "returns 404 for non-existent subscription" do
      update_params = %{
        "metadata" => %{"key" => "value"}
      }

      conn = request(:post, "/v1/subscriptions/sub_nonexistent", update_params)

      assert conn.status == 404
      body = json_response(conn)
      assert body["error"]["type"] == "invalid_request_error"
    end

    test "preserves immutable fields during update", %{subscription_id: subscription_id} do
      # Try to update immutable fields
      update_params = %{
        "created" => 99_999_999,
        "id" => "sub_modified",
        "object" => "something_else"
      }

      conn = request(:post, "/v1/subscriptions/#{subscription_id}", update_params)

      assert conn.status == 200
      body = json_response(conn)

      # Immutable fields should not change
      assert body["id"] == subscription_id
      assert body["object"] == "subscription"
      assert body["created"] != 99_999_999
    end
  end

  describe "DELETE /v1/subscriptions/:id - Cancel subscription" do
    setup do
      # Create all necessary resources
      customer_conn = request(:post, "/v1/customers", %{"email" => "john@example.com"})
      customer = json_response(customer_conn)
      customer_id = customer["id"]
      make_chargeable(customer_id)

      product_conn = request(:post, "/v1/products", %{"name" => "Premium Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "2000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      # Create subscription
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      sub_conn = request(:post, "/v1/subscriptions", subscription_params)
      subscription = json_response(sub_conn)
      subscription_id = subscription["id"]

      {:ok, customer_id: customer_id, price_id: price_id, subscription_id: subscription_id}
    end

    test "cancels subscription successfully", %{subscription_id: subscription_id} do
      conn = request(:delete, "/v1/subscriptions/#{subscription_id}", %{})

      assert conn.status == 200
      body = json_response(conn)

      assert body["id"] == subscription_id
      assert body["status"] == "canceled"
      assert body["canceled_at"] != nil
      assert body["ended_at"] != nil
    end

    test "canceled_at timestamp is set correctly", %{subscription_id: subscription_id} do
      before_cancel = PaperTiger.now()

      conn = request(:delete, "/v1/subscriptions/#{subscription_id}", %{})

      after_cancel = PaperTiger.now()

      assert conn.status == 200
      body = json_response(conn)

      canceled_at = body["canceled_at"]
      assert canceled_at >= before_cancel
      assert canceled_at <= after_cancel
    end

    test "includes items in canceled subscription response", %{subscription_id: subscription_id} do
      conn = request(:delete, "/v1/subscriptions/#{subscription_id}", %{})

      assert conn.status == 200
      body = json_response(conn)

      assert is_list(body["items"]["data"])
      assert length(body["items"]["data"]) == 1
    end

    test "returns 404 for non-existent subscription" do
      conn = request(:delete, "/v1/subscriptions/sub_nonexistent", %{})

      assert conn.status == 404
      body = json_response(conn)
      assert body["error"]["type"] == "invalid_request_error"
    end

    test "subscription cannot be canceled twice" do
      # Create a subscription and cancel it
      customer_conn = request(:post, "/v1/customers", %{"email" => "test@example.com"})
      customer = json_response(customer_conn)
      customer_id = customer["id"]

      product_conn = request(:post, "/v1/products", %{"name" => "Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "unit_amount" => "1000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      sub_conn = request(:post, "/v1/subscriptions", subscription_params)
      subscription = json_response(sub_conn)
      subscription_id = subscription["id"]

      # First cancel
      first_cancel = request(:delete, "/v1/subscriptions/#{subscription_id}", %{})
      assert first_cancel.status == 200
      first_body = json_response(first_cancel)
      first_canceled_at = first_body["canceled_at"]

      # Second cancel (should work but with same timestamp)
      second_cancel = request(:delete, "/v1/subscriptions/#{subscription_id}", %{})
      assert second_cancel.status == 200
      second_body = json_response(second_cancel)
      second_canceled_at = second_body["canceled_at"]

      assert second_body["status"] == "canceled"
      assert second_canceled_at == first_canceled_at
    end
  end

  describe "POST /v1/subscriptions/:id/resume" do
    setup do
      customer = json_response(request(:post, "/v1/customers", %{"email" => "resume@example.com"}))
      product = json_response(request(:post, "/v1/products", %{"name" => "Resumable Plan"}))

      price =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "2000"
        })
        |> json_response()

      paused =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"]}],
          "status" => "paused"
        })
        |> json_response()

      %{paused: paused}
    end

    test "activates a paused subscription and starts a new period", %{paused: paused} do
      conn = request(:post, "/v1/subscriptions/#{paused["id"]}/resume", %{})

      assert conn.status == 200
      resumed = json_response(conn)
      assert resumed["status"] == "active"
      assert resumed["current_period_start"] >= paused["current_period_start"]

      assert resumed["current_period_end"] - resumed["current_period_start"] ==
               paused["current_period_end"] - paused["current_period_start"]

      assert length(resumed["items"]["data"]) == 1

      types = "/v1/events" |> then(&request(:get, &1, %{"limit" => "100"})) |> json_response() |> Map.fetch!("data")
      assert "customer.subscription.resumed" in Enum.map(types, & &1["type"])
    end

    test "keeps the period when billing_cycle_anchor is unchanged", %{paused: paused} do
      conn = request(:post, "/v1/subscriptions/#{paused["id"]}/resume", %{"billing_cycle_anchor" => "unchanged"})

      assert conn.status == 200
      resumed = json_response(conn)
      assert resumed["status"] == "active"
      assert resumed["current_period_start"] == paused["current_period_start"]
      assert resumed["current_period_end"] == paused["current_period_end"]
    end

    test "refuses a billing_cycle_anchor Stripe does not accept", %{paused: paused} do
      conn = request(:post, "/v1/subscriptions/#{paused["id"]}/resume", %{"billing_cycle_anchor" => "tomorrow"})

      assert conn.status == 400
      assert json_response(conn)["error"]["param"] == "billing_cycle_anchor"
      assert json_response(request(:get, "/v1/subscriptions/#{paused["id"]}", %{}))["status"] == "paused"
    end

    test "refuses a subscription that is not paused", %{paused: paused} do
      assert request(:post, "/v1/subscriptions/#{paused["id"]}/resume", %{}).status == 200

      conn = request(:post, "/v1/subscriptions/#{paused["id"]}/resume", %{})

      assert conn.status == 400
      assert json_response(conn)["error"]["message"] =~ "Only a paused subscription can be resumed"
    end

    test "returns 404 for an unknown subscription" do
      assert request(:post, "/v1/subscriptions/sub_missing/resume", %{}).status == 404
    end
  end

  describe "GET /v1/subscriptions - List subscriptions" do
    setup do
      # Create multiple subscriptions for a customer
      customer_conn = request(:post, "/v1/customers", %{"email" => "john@example.com"})
      customer = json_response(customer_conn)
      customer_id = customer["id"]
      make_chargeable(customer_id)

      product_conn = request(:post, "/v1/products", %{"name" => "Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "unit_amount" => "1000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      # Create multiple subscriptions
      subscription_ids =
        Enum.reduce(1..3, [], fn i, acc ->
          subscription_params = %{
            "customer" => customer_id,
            "items" => [%{"price" => price_id, "quantity" => "#{i}"}],
            "metadata" => %{"index" => "#{i}"}
          }

          sub_conn = request(:post, "/v1/subscriptions", subscription_params)
          subscription = json_response(sub_conn)
          acc ++ [subscription["id"]]
        end)

      {:ok, customer_id: customer_id, price_id: price_id, subscription_ids: subscription_ids}
    end

    test "the status filter follows Stripe's documented contract", %{
      customer_id: customer_id,
      price_id: price_id,
      subscription_ids: subscription_ids
    } do
      # One canceled subscription, one expired due to incomplete payment,
      # alongside the three active ones from setup.
      canceled_id = hd(subscription_ids)
      request(:delete, "/v1/subscriptions/#{canceled_id}", %{})

      expired_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer_id,
          "items" => [%{"price" => price_id, "quantity" => "1"}],
          "status" => "incomplete_expired"
        })

      expired_id = json_response(expired_conn)["id"]

      list = fn params ->
        conn = request(:get, "/v1/subscriptions", Map.put(params, "customer", customer_id))
        assert conn.status == 200
        json_response(conn)["data"] |> MapSet.new(& &1["id"])
      end

      # No value: everything that has not been canceled.
      default_ids = list.(%{})
      refute MapSet.member?(default_ids, canceled_id)
      assert MapSet.member?(default_ids, expired_id)
      assert MapSet.size(default_ids) == 3

      # "all": every status.
      all_ids = list.(%{"status" => "all"})
      assert MapSet.member?(all_ids, canceled_id)
      assert MapSet.member?(all_ids, expired_id)
      assert MapSet.size(all_ids) == 4

      # "ended": canceled plus expired-due-to-incomplete-payment.
      ended_ids = list.(%{"status" => "ended"})
      assert ended_ids == MapSet.new([canceled_id, expired_id])

      # A literal status still matches literally.
      canceled_ids = list.(%{"status" => "canceled"})
      assert canceled_ids == MapSet.new([canceled_id])
    end

    test "lists all subscriptions", %{subscription_ids: subscription_ids} do
      conn = request(:get, "/v1/subscriptions", %{})

      assert conn.status == 200
      body = json_response(conn)

      assert is_list(body["data"])
      assert length(body["data"]) >= 3

      # Verify all created subscriptions are in the list
      listed_ids = Enum.map(body["data"], & &1["id"])

      for id <- subscription_ids do
        assert id in listed_ids
      end
    end

    test "lists subscriptions with limit", %{subscription_ids: _subscription_ids} do
      conn = request(:get, "/v1/subscriptions", %{"limit" => "2"})

      assert conn.status == 200
      body = json_response(conn)

      assert length(body["data"]) == 2
      assert body["has_more"] == true
    end

    test "filters subscriptions by customer", %{customer_id: customer_id} do
      # Create another customer with subscription
      other_customer_conn = request(:post, "/v1/customers", %{"email" => "other@example.com"})
      other_customer = json_response(other_customer_conn)
      other_customer_id = other_customer["id"]

      product_conn = request(:post, "/v1/products", %{"name" => "Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "unit_amount" => "1000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      subscription_params = %{
        "customer" => other_customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}]
      }

      request(:post, "/v1/subscriptions", subscription_params)

      # List subscriptions filtered by customer
      conn = request(:get, "/v1/subscriptions", %{"customer" => customer_id})

      assert conn.status == 200
      body = json_response(conn)

      # All returned subscriptions should belong to the specified customer
      for subscription <- body["data"] do
        assert subscription["customer"] == customer_id
      end
    end

    test "returns pagination metadata", %{subscription_ids: _subscription_ids} do
      conn = request(:get, "/v1/subscriptions", %{"limit" => "2"})

      assert conn.status == 200
      body = json_response(conn)

      assert is_list(body["data"])
      assert body["has_more"] == true
      assert body["object"] == "list"
      assert body["url"] == "/v1/subscriptions"
    end

    test "lists subscriptions with starting_after cursor" do
      # Create 5 subscriptions to test pagination
      customer_conn = request(:post, "/v1/customers", %{"email" => "cursor@example.com"})
      customer = json_response(customer_conn)
      customer_id = customer["id"]

      product_conn = request(:post, "/v1/products", %{"name" => "Plan"})
      product = json_response(product_conn)
      product_id = product["id"]

      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "unit_amount" => "1000"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      price = json_response(price_conn)
      price_id = price["id"]

      _sub_ids =
        Enum.reduce(1..5, [], fn _i, acc ->
          subscription_params = %{
            "customer" => customer_id,
            "items" => [%{"price" => price_id, "quantity" => "1"}]
          }

          sub_conn = request(:post, "/v1/subscriptions", subscription_params)
          subscription = json_response(sub_conn)

          # Small delay to ensure different timestamps
          Process.sleep(10)

          acc ++ [subscription["id"]]
        end)

      # Get first page
      first_page = request(:get, "/v1/subscriptions", %{"limit" => "2"})
      assert first_page.status == 200
      first_body = json_response(first_page)
      assert length(first_body["data"]) == 2

      # Get next page using cursor
      cursor = Enum.at(first_body["data"], 1)["id"]

      second_page =
        request(:get, "/v1/subscriptions", %{"limit" => "2", "starting_after" => cursor})

      assert second_page.status == 200
      second_body = json_response(second_page)
      assert second_body["data"] != []

      # Verify no overlap between pages
      first_ids = Enum.map(first_body["data"], & &1["id"])
      second_ids = Enum.map(second_body["data"], & &1["id"])

      intersection = Enum.filter(first_ids, fn id -> id in second_ids end)
      assert Enum.empty?(intersection)
    end
  end

  describe "Complete billing flow" do
    test "creates, updates, and cancels subscription with trial period" do
      # 1. Create customer
      customer_params = %{
        "email" => "billing@example.com",
        "name" => "Billing Test"
      }

      customer_conn = request(:post, "/v1/customers", customer_params)
      assert customer_conn.status == 200
      customer = json_response(customer_conn)
      customer_id = customer["id"]

      # 2. Create product
      product_conn = request(:post, "/v1/products", %{"name" => "Billing Plan"})
      assert product_conn.status == 200
      product = json_response(product_conn)
      product_id = product["id"]

      # 3. Create price
      price_params = %{
        "currency" => "usd",
        "product" => product_id,
        "recurring" => %{"interval" => "month"},
        "unit_amount" => "9999"
      }

      price_conn = request(:post, "/v1/prices", price_params)
      assert price_conn.status == 200
      price = json_response(price_conn)
      price_id = price["id"]

      # 4. Create subscription with trial
      subscription_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price_id, "quantity" => "1"}],
        "metadata" => %{"order_id" => "ORD-12345"},
        "trial_period_days" => "14"
      }

      sub_conn = request(:post, "/v1/subscriptions", subscription_params)
      assert sub_conn.status == 200
      subscription = json_response(sub_conn)
      subscription_id = subscription["id"]

      assert subscription["status"] == "trialing"
      assert subscription["trial_end"] != nil
      assert subscription["metadata"]["order_id"] == "ORD-12345"

      # 5. Retrieve subscription to verify
      retrieve_conn = request(:get, "/v1/subscriptions/#{subscription_id}", %{})
      assert retrieve_conn.status == 200
      retrieved = json_response(retrieve_conn)

      assert retrieved["id"] == subscription_id
      assert retrieved["status"] == "trialing"
      assert length(retrieved["items"]["data"]) == 1

      # 6. Update subscription (add metadata)
      update_params = %{
        "metadata" => %{"order_id" => "ORD-12345", "updated" => "true"}
      }

      update_conn = request(:post, "/v1/subscriptions/#{subscription_id}", update_params)
      assert update_conn.status == 200
      updated = json_response(update_conn)

      assert updated["metadata"]["updated"] == "true"

      # 7. Set cancel_at_period_end
      cancel_update = %{
        "cancel_at_period_end" => true
      }

      cancel_conn = request(:post, "/v1/subscriptions/#{subscription_id}", cancel_update)
      assert cancel_conn.status == 200
      updated_for_cancel = json_response(cancel_conn)

      assert updated_for_cancel["cancel_at_period_end"] == true
      # Should still be trialing
      assert updated_for_cancel["status"] == "trialing"

      # 8. Cancel subscription immediately
      delete_conn = request(:delete, "/v1/subscriptions/#{subscription_id}", %{})
      assert delete_conn.status == 200
      canceled = json_response(delete_conn)

      assert canceled["status"] == "canceled"
      assert canceled["canceled_at"] != nil
      assert canceled["ended_at"] != nil

      # 9. Verify subscription is in canceled state
      final_retrieve = request(:get, "/v1/subscriptions/#{subscription_id}", %{})
      assert final_retrieve.status == 200
      final = json_response(final_retrieve)

      assert final["status"] == "canceled"
      assert final["canceled_at"] != nil
    end

    test "creates multiple subscriptions for same customer and lists them filtered" do
      # Create customer
      customer_conn = request(:post, "/v1/customers", %{"email" => "multi@example.com"})
      assert customer_conn.status == 200
      customer = json_response(customer_conn)
      customer_id = customer["id"]
      make_chargeable(customer_id)

      # Create two products and prices
      product1_conn = request(:post, "/v1/products", %{"name" => "Plan A"})
      product1 = json_response(product1_conn)
      product1_id = product1["id"]

      product2_conn = request(:post, "/v1/products", %{"name" => "Plan B"})
      product2 = json_response(product2_conn)
      product2_id = product2["id"]

      price1_params = %{
        "currency" => "usd",
        "product" => product1_id,
        "unit_amount" => "1000"
      }

      price1_conn = request(:post, "/v1/prices", price1_params)
      price1 = json_response(price1_conn)
      price1_id = price1["id"]

      price2_params = %{
        "currency" => "usd",
        "product" => product2_id,
        "unit_amount" => "2000"
      }

      price2_conn = request(:post, "/v1/prices", price2_params)
      price2 = json_response(price2_conn)
      price2_id = price2["id"]

      # Create two subscriptions
      sub1_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price1_id, "quantity" => "1"}],
        "metadata" => %{"plan" => "A"}
      }

      sub1_conn = request(:post, "/v1/subscriptions", sub1_params)
      assert sub1_conn.status == 200
      sub1 = json_response(sub1_conn)
      sub1_id = sub1["id"]

      sub2_params = %{
        "customer" => customer_id,
        "items" => [%{"price" => price2_id, "quantity" => "1"}],
        "metadata" => %{"plan" => "B"}
      }

      sub2_conn = request(:post, "/v1/subscriptions", sub2_params)
      assert sub2_conn.status == 200
      sub2 = json_response(sub2_conn)
      sub2_id = sub2["id"]

      # List subscriptions for this customer
      list_conn = request(:get, "/v1/subscriptions", %{"customer" => customer_id})
      assert list_conn.status == 200
      list_body = json_response(list_conn)

      assert is_list(list_body["data"])
      assert length(list_body["data"]) >= 2

      listed_ids = Enum.map(list_body["data"], & &1["id"])
      assert sub1_id in listed_ids
      assert sub2_id in listed_ids

      # Cancel first subscription
      cancel_conn = request(:delete, "/v1/subscriptions/#{sub1_id}", %{})
      assert cancel_conn.status == 200

      # Verify first is canceled, second is still active
      sub1_final = request(:get, "/v1/subscriptions/#{sub1_id}", %{})
      sub1_final_body = json_response(sub1_final)
      assert sub1_final_body["status"] == "canceled"

      sub2_final = request(:get, "/v1/subscriptions/#{sub2_id}", %{})
      sub2_final_body = json_response(sub2_final)
      assert sub2_final_body["status"] == "active"
    end
  end

  describe "Subscription update with proration invoice" do
    setup do
      # Create customer
      cust_conn = request(:post, "/v1/customers", %{"email" => "proration@example.com"})
      customer = json_response(cust_conn)

      # Create product and price
      prod_conn = request(:post, "/v1/products", %{"name" => "Proration Test Plan"})
      product = json_response(prod_conn)

      price_conn =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "5000"
        })

      price = json_response(price_conn)

      # Create subscription
      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"], "quantity" => "1"}],
          "status" => "active"
        })

      subscription = json_response(sub_conn)

      %{customer: customer, price: price, product: product, subscription: subscription}
    end

    test "the proration invoice carries the price currency and prorated amounts", %{
      customer: customer
    } do
      payment_method = create_attached_payment_method(customer["id"])
      prod_conn = request(:post, "/v1/products", %{"name" => "EUR Plan"})
      product = json_response(prod_conn)

      eur_price_conn =
        request(:post, "/v1/prices", %{
          "currency" => "eur",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "19500"
        })

      eur_price = json_response(eur_price_conn)

      eur_target_conn =
        request(:post, "/v1/prices", %{
          "currency" => "eur",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "99500"
        })

      eur_target = json_response(eur_target_conn)

      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => payment_method["id"],
          "items" => [%{"price" => eur_price["id"], "quantity" => "1"}],
          "status" => "active"
        })

      sub = json_response(sub_conn)
      existing_item = hd(sub["items"]["data"])

      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [
            %{"deleted" => "true", "id" => existing_item["id"]},
            %{"price" => eur_target["id"], "quantity" => "1"}
          ],
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)

      inv_conn = request(:get, "/v1/invoices/#{updated["latest_invoice"]}", %{})
      invoice = json_response(inv_conn)
      assert invoice["currency"] == "eur"
      assert invoice["status"] == "paid"
      # Credit ~-19500 + charge ~99500 at a ~1.0 remaining ratio on a fresh
      # subscription; a clock tick may shave a cent, so bounds not equality.
      assert invoice["amount_paid"] >= 79_900 and invoice["amount_paid"] <= 80_000

      lines = invoice["lines"]["data"]
      assert length(lines) == 2
      assert Enum.all?(lines, & &1["proration"])
      assert Enum.all?(lines, &(&1["currency"] == "eur"))
      assert Enum.all?(lines, &(&1["invoice"] == invoice["id"]))
      assert Enum.sum(Enum.map(lines, & &1["amount"])) == invoice["total"]
    end

    test "adding an item by price leaves unmentioned items alone", %{
      price: price,
      subscription: sub
    } do
      prod_conn = request(:post, "/v1/products", %{"name" => "Support Add-on"})
      product = json_response(prod_conn)

      addon_price_conn =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "1500"
        })

      addon_price = json_response(addon_price_conn)

      # The deltas real integrations send: just the new item. Stripe leaves
      # every unmentioned item alone; deleting them turned "add an add-on"
      # into "replace the whole subscription".
      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"price" => addon_price["id"], "quantity" => "1"}],
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)

      item_prices = updated["items"]["data"] |> Enum.map(& &1["price"]["id"]) |> Enum.sort()
      assert item_prices == Enum.sort([price["id"], addon_price["id"]])
    end

    test "an item marked deleted is removed by the update", %{
      customer: customer,
      price: price,
      subscription: sub
    } do
      _ = customer

      prod_conn = request(:post, "/v1/products", %{"name" => "Upgrade Target Plan"})
      product = json_response(prod_conn)

      new_price_conn =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "9000"
        })

      new_price = json_response(new_price_conn)

      get_conn = request(:get, "/v1/subscriptions/#{sub["id"]}", %{})
      existing_item = hd(json_response(get_conn)["items"]["data"])

      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [
            %{"deleted" => "true", "id" => existing_item["id"]},
            %{"price" => new_price["id"], "quantity" => "1"}
          ],
          "proration_behavior" => "create_prorations"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)

      item_prices = Enum.map(updated["items"]["data"], & &1["price"]["id"])
      assert item_prices == [new_price["id"]]
      refute price["id"] in item_prices
    end

    test "creates proration invoice when proration_behavior is always_invoice", %{
      price: price,
      subscription: sub
    } do
      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"price" => price["id"], "quantity" => "3"}],
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)

      # latest_invoice should be set to a string invoice ID
      assert is_binary(updated["latest_invoice"])
      assert String.starts_with?(updated["latest_invoice"], "in_")

      # The invoice should be retrievable
      inv_conn = request(:get, "/v1/invoices/#{updated["latest_invoice"]}", %{})
      assert inv_conn.status == 200
      invoice = json_response(inv_conn)
      assert updated["status"] == "past_due"
      assert invoice["status"] == "open"
      assert String.starts_with?(invoice["number"], "inv_")
      assert invoice["paid"] == false
      assert invoice["amount_due"] > 0
      assert invoice["amount_paid"] == 0
      assert invoice["amount_remaining"] == invoice["amount_due"]
      assert is_nil(invoice["status_transitions"]["paid_at"])
      assert invoice["subscription"] == sub["id"]
      assert invoice["customer"] == sub["customer"]

      lines = invoice["lines"]["data"]
      assert length(lines) == 2
      assert Enum.all?(lines, & &1["proration"])
      assert Enum.sum(Enum.map(lines, & &1["amount"])) == invoice["total"]

      lines_conn = request(:get, "/v1/invoices/#{invoice["id"]}/lines", %{})
      assert lines_conn.status == 200
      listed_lines = json_response(lines_conn)["data"]
      assert Enum.sort(Enum.map(listed_lines, & &1["id"])) == Enum.sort(Enum.map(lines, & &1["id"]))
    end

    test "creates proration invoice when proration_behavior is create_prorations", %{
      price: price,
      subscription: sub
    } do
      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"price" => price["id"], "quantity" => "2"}],
          "proration_behavior" => "create_prorations"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)

      assert is_binary(updated["latest_invoice"])
      assert String.starts_with?(updated["latest_invoice"], "in_")

      inv_conn = request(:get, "/v1/invoices/#{updated["latest_invoice"]}", %{})
      assert inv_conn.status == 200
      invoice = json_response(inv_conn)
      assert invoice["status"] == "draft"
      # A draft has no number until it is finalized.
      assert invoice["number"] == nil
      assert invoice["subscription"] == sub["id"]

      lines = invoice["lines"]["data"]
      assert length(lines) == 2
      assert Enum.all?(lines, & &1["proration"])
      assert Enum.sum(Enum.map(lines, & &1["amount"])) == invoice["total"]
    end

    test "does not create invoice when proration_behavior is none", %{
      price: price,
      subscription: sub
    } do
      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"price" => price["id"], "quantity" => "2"}],
          "proration_behavior" => "none"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)

      # No proration, so the latest invoice is still the one issued at creation.
      assert updated["latest_invoice"] == sub["latest_invoice"]
    end

    test "does not create proration invoice when no billable items changed", %{
      subscription: sub
    } do
      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "metadata" => %{"flag" => "no-billing-change"},
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)
      assert updated["latest_invoice"] == sub["latest_invoice"]

      list_conn = request(:get, "/v1/invoices", %{"subscription" => sub["id"]})
      assert list_conn.status == 200
      list = json_response(list_conn)
      assert Enum.map(list["data"], & &1["id"]) == [sub["latest_invoice"]]
    end

    test "auto-pays proration invoice when subscription has default_payment_method", %{
      customer: customer,
      price: price,
      subscription: sub
    } do
      # Create and attach a payment method
      pm_conn =
        request(:post, "/v1/payment_methods", %{
          "card" => %{"brand" => "visa", "exp_month" => 12, "exp_year" => 2030, "last4" => "4242"},
          "type" => "card"
        })

      pm = json_response(pm_conn)

      request(:post, "/v1/payment_methods/#{pm["id"]}/attach", %{
        "customer" => customer["id"]
      })

      # Set default payment method on subscription
      request(:post, "/v1/subscriptions/#{sub["id"]}", %{
        "default_payment_method" => pm["id"]
      })

      # Update with proration — should auto-pay
      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"price" => price["id"], "quantity" => "5"}],
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)
      assert is_binary(updated["latest_invoice"])

      inv_conn = request(:get, "/v1/invoices/#{updated["latest_invoice"]}", %{})
      invoice = json_response(inv_conn)
      assert invoice["status"] == "paid"
      assert invoice["paid"] == true
      assert invoice["amount_due"] > 0
      assert invoice["amount_paid"] == invoice["amount_due"]
      assert invoice["amount_remaining"] == 0
      assert is_integer(invoice["status_transitions"]["paid_at"])
    end

    test "auto-pays with the customer invoice-settings payment method", %{
      customer: customer,
      subscription: sub
    } do
      payment_method = create_attached_payment_method(customer["id"])

      customer_conn =
        request(:post, "/v1/customers/#{customer["id"]}", %{
          "invoice_settings" => %{"default_payment_method" => payment_method["id"]}
        })

      assert customer_conn.status == 200
      [item] = sub["items"]["data"]

      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"id" => item["id"], "quantity" => "2"}],
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)
      invoice = request(:get, "/v1/invoices/#{updated["latest_invoice"]}", %{}) |> json_response()
      assert updated["status"] == "active"
      assert invoice["status"] == "paid"
      assert invoice["paid"] == true
    end

    test "auto-pays with the customer default source", %{
      customer: customer,
      subscription: sub
    } do
      source = create_chargeable_source(customer["id"])

      customer_conn =
        request(:post, "/v1/customers/#{customer["id"]}", %{
          "default_source" => source["id"]
        })

      assert customer_conn.status == 200
      [item] = sub["items"]["data"]

      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"id" => item["id"], "quantity" => "2"}],
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)
      invoice = request(:get, "/v1/invoices/#{updated["latest_invoice"]}", %{}) |> json_response()
      assert updated["status"] == "active"
      assert invoice["status"] == "paid"
      assert invoice["paid"] == true
    end

    test "default_incomplete marks an unpaid proration update past_due", %{
      subscription: sub
    } do
      [item] = sub["items"]["data"]

      update_conn =
        request(:post, "/v1/subscriptions/#{sub["id"]}", %{
          "items" => [%{"id" => item["id"], "quantity" => "2"}],
          "payment_behavior" => "default_incomplete",
          "proration_behavior" => "always_invoice"
        })

      assert update_conn.status == 200
      updated = json_response(update_conn)
      invoice = request(:get, "/v1/invoices/#{updated["latest_invoice"]}", %{}) |> json_response()
      assert updated["status"] == "past_due"
      assert invoice["status"] == "open"
      assert invoice["paid"] == false
    end
  end

  describe "Subscription creation with payment_behavior default_incomplete" do
    setup do
      cust_conn = request(:post, "/v1/customers", %{"email" => "pi@example.com"})
      customer = json_response(cust_conn)

      prod_conn = request(:post, "/v1/products", %{"name" => "PI Test Plan"})
      product = json_response(prod_conn)

      price_conn =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "9900"
        })

      price = json_response(price_conn)

      %{customer: customer, price: price}
    end

    test "creates invoice and payment intent for default_incomplete", %{customer: customer, price: price} do
      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"], "quantity" => "2"}],
          "payment_behavior" => "default_incomplete"
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)

      assert sub["status"] == "incomplete"
      assert is_binary(sub["latest_invoice"])
      assert String.starts_with?(sub["latest_invoice"], "in_")

      # Invoice should exist and have a payment_intent
      inv_conn = request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{})
      assert inv_conn.status == 200
      invoice = json_response(inv_conn)
      assert invoice["subscription"] == sub["id"]
      assert invoice["customer"] == customer["id"]
      assert invoice["status"] == "open"
      assert invoice["paid"] == false
      assert invoice["amount_paid"] == 0
      assert invoice["amount_remaining"] == invoice["amount_due"]
      assert is_binary(invoice["payment_intent"])
      assert String.starts_with?(invoice["payment_intent"], "pi_")

      # Payment intent should exist with correct amount
      pi_conn = request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{})
      assert pi_conn.status == 200
      pi = json_response(pi_conn)
      assert pi["status"] == "requires_payment_method"
      assert pi["amount"] == 19_800
      assert pi["client_secret"] != nil
      assert pi["invoice"] == invoice["id"]
    end

    test "applies automatic tax to default_incomplete subscription invoice", %{customer: customer, price: price} do
      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "automatic_tax" => %{"enabled" => true},
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"], "quantity" => "2"}],
          "metadata" => %{"tax_country" => "US"},
          "payment_behavior" => "default_incomplete"
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)
      assert sub["automatic_tax"]["enabled"] == true
      assert is_binary(sub["latest_invoice"])

      inv_conn = request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{})
      invoice = json_response(inv_conn)

      assert invoice["automatic_tax"]["enabled"] == true
      assert invoice["subtotal"] == 19_800
      assert invoice["tax"] == 1485
      assert invoice["total_details"]["amount_tax"] == 1485
      assert invoice["total"] == 21_285
      assert invoice["amount_due"] == 21_285
      assert invoice["amount_remaining"] == 21_285

      [line] = invoice["lines"]["data"]
      assert line["amount"] == 19_800
      assert [%{"amount" => 1485, "taxable_amount" => 19_800}] = line["tax_amounts"]
      assert [%{"amount" => 1485, "tax_behavior" => "exclusive", "taxable_amount" => 19_800}] = line["taxes"]

      pi_conn = request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{})
      pi = json_response(pi_conn)
      assert pi["amount"] == 21_285
    end

    test "expands latest_invoice.payment_intent", %{customer: customer, price: price} do
      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "expand[]" => "latest_invoice.payment_intent",
          "items" => [%{"price" => price["id"], "quantity" => "1"}],
          "payment_behavior" => "default_incomplete"
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)

      # latest_invoice should be expanded to a map
      assert is_map(sub["latest_invoice"])
      assert sub["latest_invoice"]["object"] == "invoice"

      # payment_intent should be expanded inside the invoice
      pi = sub["latest_invoice"]["payment_intent"]
      assert is_map(pi)
      assert pi["object"] == "payment_intent"
      assert pi["status"] == "requires_payment_method"
      assert pi["client_secret"] != nil
    end

    test "auto-confirms PI when default_payment_method provided", %{customer: customer, price: price} do
      # Create a payment method
      pm_conn =
        request(:post, "/v1/payment_methods", %{
          "card" => %{"cvc" => "123", "exp_month" => "12", "exp_year" => "2030", "number" => "4242424242424242"},
          "type" => "card"
        })

      pm = json_response(pm_conn)

      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => pm["id"],
          "items" => [%{"price" => price["id"], "quantity" => "1"}],
          "payment_behavior" => "default_incomplete"
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)

      # With payment method, subscription should be active (auto-confirmed)
      assert sub["status"] == "active"
      assert is_binary(sub["latest_invoice"])

      # PI should be succeeded
      inv_conn = request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{})
      invoice = json_response(inv_conn)
      assert invoice["status"] == "paid"

      pi_conn = request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{})
      pi = json_response(pi_conn)
      assert pi["status"] == "succeeded"
      assert pi["payment_method"] == pm["id"]
    end

    test "uses the customer invoice-settings payment method", %{customer: customer, price: price} do
      payment_method = create_attached_payment_method(customer["id"])

      customer_conn =
        request(:post, "/v1/customers/#{customer["id"]}", %{
          "invoice_settings" => %{"default_payment_method" => payment_method["id"]}
        })

      assert customer_conn.status == 200

      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"], "quantity" => "1"}],
          "payment_behavior" => "default_incomplete"
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)
      invoice = request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}) |> json_response()
      payment_intent = request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}) |> json_response()

      assert sub["status"] == "active"
      assert invoice["status"] == "paid"
      assert payment_intent["status"] == "succeeded"
      assert payment_intent["payment_method"] == payment_method["id"]
    end

    test "uses the customer default source", %{customer: customer, price: price} do
      source = create_chargeable_source(customer["id"])

      customer_conn =
        request(:post, "/v1/customers/#{customer["id"]}", %{
          "default_source" => source["id"]
        })

      assert customer_conn.status == 200

      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"], "quantity" => "1"}],
          "payment_behavior" => "default_incomplete"
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)
      invoice = request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}) |> json_response()
      payment_intent = request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}) |> json_response()

      assert sub["status"] == "active"
      assert invoice["status"] == "paid"
      assert payment_intent["status"] == "succeeded"
      assert payment_intent["source"] == source["id"]
      assert is_nil(payment_intent["payment_method"])
    end

    test "a trialing subscription gets a paid invoice for 0 and no payment intent", %{customer: customer, price: price} do
      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"], "quantity" => "1"}],
          "payment_behavior" => "default_incomplete",
          "trial_period_days" => "14"
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)

      assert sub["status"] == "trialing"

      invoice = json_response(request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}))
      assert invoice["status"] == "paid"
      assert invoice["amount_due"] == 0
      assert invoice["total"] == 0
      assert invoice["payment_intent"] == nil
      assert invoice["billing_reason"] == "subscription_create"
      assert json_response(request(:get, "/v1/payment_intents", %{}))["data"] == []
    end
  end

  describe "the first invoice of a new subscription" do
    setup do
      customer = json_response(request(:post, "/v1/customers", %{"email" => "first-invoice@example.com"}))
      product = json_response(request(:post, "/v1/products", %{"name" => "First Invoice Plan"}))

      price =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "3000"
        })
        |> json_response()

      %{customer: customer, price: price, product: product}
    end

    test "is paid by the customer's default payment method, and the subscription starts active", %{
      customer: customer,
      price: price
    } do
      make_chargeable(customer["id"])

      sub = create_test_subscription(customer["id"], price["id"])

      assert sub["status"] == "active"

      invoice = json_response(request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}))
      assert invoice["status"] == "paid"
      assert invoice["paid"] == true
      assert invoice["subscription"] == sub["id"]
      assert invoice["billing_reason"] == "subscription_create"
      assert invoice["amount_due"] == 3000
      assert invoice["amount_paid"] == 3000
      assert invoice["amount_remaining"] == 0
      assert String.starts_with?(invoice["number"], "inv_")
      assert [%{"amount" => 3000}] = invoice["lines"]["data"]

      payment_intent = json_response(request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}))
      assert payment_intent["status"] == "succeeded"
      assert payment_intent["amount"] == 3000
      assert payment_intent["invoice"] == invoice["id"]

      charge = json_response(request(:get, "/v1/charges/#{invoice["charge"]}", %{}))
      assert charge["id"] == payment_intent["latest_charge"]
      assert charge["status"] == "succeeded"
      assert charge["amount"] == 3000
      assert String.starts_with?(charge["balance_transaction"], "txn_")
    end

    test "emits its events in order, each carrying its object as it stood", %{customer: customer, price: price} do
      make_chargeable(customer["id"])
      capture_events(customer["id"])

      sub = create_test_subscription(customer["id"], price["id"])
      events = captured_events()

      assert Enum.map(events, &elem(&1, 0)) == [
               "subscription.created",
               "invoice.created",
               "invoice.finalized",
               "payment_intent.created",
               "charge.succeeded",
               "payment_intent.succeeded",
               "invoice.paid",
               "invoice.payment_succeeded"
             ]

      object = fn name -> events |> List.keyfind(name, 0) |> elem(1) end

      # The subscription's event names an invoice that already exists.
      created = object.("subscription.created")
      assert created.id == sub["id"]
      assert created.status == "active"
      assert created.latest_invoice == sub["latest_invoice"]

      assert {"subscription.created", _object, {:ok, %{status: "open"}}} =
               List.keyfind(events, "subscription.created", 0)

      # The invoice is finalized open, already tied to its payment intent.
      finalized = object.("invoice.finalized")
      assert finalized.status == "open"
      assert finalized.paid == false
      assert String.starts_with?(finalized.payment_intent, "pi_")

      assert object.("payment_intent.created").status == "requires_confirmation"

      succeeded = object.("payment_intent.succeeded")
      assert succeeded.status == "succeeded"
      assert succeeded.latest_charge == object.("charge.succeeded").id

      paid = object.("invoice.paid")
      assert paid.status == "paid"
      assert paid.charge == succeeded.latest_charge
    end

    test "stays open, and the subscription incomplete, when there is nothing to charge", %{
      customer: customer,
      price: price
    } do
      sub = create_test_subscription(customer["id"], price["id"])

      assert sub["status"] == "incomplete"

      invoice = json_response(request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}))
      assert invoice["status"] == "open"
      assert invoice["paid"] == false
      assert invoice["amount_remaining"] == 3000
      assert invoice["attempted"] == false

      payment_intent = json_response(request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}))
      assert payment_intent["status"] == "requires_payment_method"
      assert json_response(request(:get, "/v1/charges", %{}))["data"] == []
      refute "invoice.paid" in event_types()
    end

    test "stays open with a failed charge when the default payment method declines", %{customer: customer, price: price} do
      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => "pm_card_chargeDeclinedInsufficientFunds",
          "items" => [%{"price" => price["id"]}]
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)
      assert sub["status"] == "incomplete"

      invoice = json_response(request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}))
      assert invoice["status"] == "open"
      assert invoice["attempted"] == true
      assert invoice["attempt_count"] == 1

      payment_intent = json_response(request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}))
      assert payment_intent["status"] == "requires_payment_method"
      assert payment_intent["last_payment_error"]["decline_code"] == "insufficient_funds"

      charge = json_response(request(:get, "/v1/charges/#{invoice["charge"]}", %{}))
      assert charge["status"] == "failed"

      types = event_types()
      assert "invoice.payment_failed" in types
      assert "payment_intent.payment_failed" in types
      assert "charge.failed" in types
    end

    test "is refused with error_if_incomplete when it cannot be paid, and nothing is created", %{
      customer: customer,
      price: price
    } do
      conn =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"]}],
          "payment_behavior" => "error_if_incomplete"
        })

      assert conn.status == 400
      assert json_response(conn)["error"]["message"] =~ "no attached payment source or default payment method"

      declined =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => "pm_card_chargeDeclined",
          "items" => [%{"price" => price["id"]}],
          "payment_behavior" => "error_if_incomplete"
        })

      assert declined.status == 402
      assert json_response(declined)["error"]["code"] == "card_declined"

      assert json_response(request(:get, "/v1/subscriptions", %{"status" => "all"}))["data"] == []
      assert json_response(request(:get, "/v1/invoices", %{}))["data"] == []
      assert event_types() -- ["customer.created", "product.created", "price.created", "plan.created"] == []
    end

    test "is open with a due date for send_invoice, and the subscription active", %{customer: customer, price: price} do
      sub_conn =
        request(:post, "/v1/subscriptions", %{
          "collection_method" => "send_invoice",
          "customer" => customer["id"],
          "days_until_due" => "14",
          "items" => [%{"price" => price["id"]}]
        })

      assert sub_conn.status == 200
      sub = json_response(sub_conn)
      assert sub["status"] == "active"
      assert sub["collection_method"] == "send_invoice"

      invoice = json_response(request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}))
      assert invoice["status"] == "open"
      assert invoice["collection_method"] == "send_invoice"
      assert invoice["payment_intent"] == nil
      assert invoice["due_date"] - invoice["created"] == 14 * 86_400
    end

    test "is not charged to a payment method that does not exist or is someone else's", %{
      customer: customer,
      price: price
    } do
      missing =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => "pm_missing",
          "items" => [%{"price" => price["id"]}]
        })

      assert missing.status == 404
      assert json_response(missing)["error"]["param"] == "default_payment_method"

      other = json_response(request(:post, "/v1/customers", %{"email" => "someone-else@example.com"}))
      theirs = create_attached_payment_method(other["id"])

      foreign =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => theirs["id"],
          "items" => [%{"price" => price["id"]}]
        })

      assert foreign.status == 400
      assert json_response(foreign)["error"]["message"] =~ "must be attached to the customer"

      assert json_response(request(:get, "/v1/subscriptions", %{"status" => "all"}))["data"] == []
      assert json_response(request(:get, "/v1/charges", %{}))["data"] == []
    end

    test "is left open when the customer's stored default points at nothing", %{customer: customer, price: price} do
      conn =
        request(:post, "/v1/customers/#{customer["id"]}", %{
          "invoice_settings" => %{"default_payment_method" => "pm_gone"}
        })

      assert conn.status == 200

      sub = create_test_subscription(customer["id"], price["id"])

      assert sub["status"] == "incomplete"
      assert json_response(request(:get, "/v1/charges", %{}))["data"] == []
    end

    test "is replayed whole under an idempotency key", %{customer: customer, price: price} do
      make_chargeable(customer["id"])
      params = %{"customer" => customer["id"], "items" => [%{"price" => price["id"], "quantity" => "1"}]}
      headers = [{"idempotency-key", "one-subscription"}]

      first = request(:post, "/v1/subscriptions", params, headers)
      second = request(:post, "/v1/subscriptions", params, headers)

      assert first.status == 200
      assert Plug.Conn.get_resp_header(second, "x-idempotency-cached") == ["true"]
      assert json_response(second) == json_response(first)
      assert length(json_response(second)["items"]["data"]) == 1
      assert length(json_response(request(:get, "/v1/subscriptions", %{}))["data"]) == 1
    end

    test "is paid for 0 with no payment when the price is free", %{customer: customer, product: product} do
      free =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "0"
        })
        |> json_response()

      sub = create_test_subscription(customer["id"], free["id"])

      assert sub["status"] == "active"

      invoice = json_response(request(:get, "/v1/invoices/#{sub["latest_invoice"]}", %{}))
      assert invoice["status"] == "paid"
      assert invoice["total"] == 0
      assert invoice["payment_intent"] == nil
    end

    test "agrees with a seeded status", %{customer: customer, price: price} do
      seed = fn status ->
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "items" => [%{"price" => price["id"]}],
          "status" => status
        })
        |> json_response()
      end

      active = seed.("active")
      assert active["status"] == "active"
      paid = json_response(request(:get, "/v1/invoices/#{active["latest_invoice"]}", %{}))
      assert paid["status"] == "paid"
      assert paid["paid_out_of_band"] == true
      assert paid["payment_intent"] == nil

      past_due = seed.("past_due")
      assert past_due["status"] == "past_due"
      owed = json_response(request(:get, "/v1/invoices/#{past_due["latest_invoice"]}", %{}))
      assert owed["status"] == "open"
      assert String.starts_with?(owed["payment_intent"], "pi_")
    end
  end

  describe "paying the first invoice of an incomplete subscription" do
    setup do
      customer = json_response(request(:post, "/v1/customers", %{"email" => "pay-later@example.com"}))
      product = json_response(request(:post, "/v1/products", %{"name" => "Pay Later Plan"}))

      price =
        request(:post, "/v1/prices", %{
          "currency" => "usd",
          "product" => product["id"],
          "recurring" => %{"interval" => "month"},
          "unit_amount" => "3000"
        })
        |> json_response()

      subscription = create_test_subscription(customer["id"], price["id"])
      assert subscription["status"] == "incomplete"

      invoice = json_response(request(:get, "/v1/invoices/#{subscription["latest_invoice"]}", %{}))

      %{customer: customer, invoice: invoice, price: price, subscription: subscription}
    end

    test "confirming the invoice's payment intent pays the invoice and activates the subscription", %{
      invoice: invoice,
      subscription: subscription
    } do
      conn =
        request(:post, "/v1/payment_intents/#{invoice["payment_intent"]}/confirm", %{"payment_method" => "pm_card_visa"})

      assert conn.status == 200
      payment_intent = json_response(conn)
      assert payment_intent["status"] == "succeeded"

      paid = json_response(request(:get, "/v1/invoices/#{invoice["id"]}", %{}))
      assert paid["status"] == "paid"
      assert paid["paid"] == true
      assert paid["amount_paid"] == 3000
      assert paid["amount_remaining"] == 0
      assert paid["charge"] == payment_intent["latest_charge"]
      assert paid["attempted"] == true

      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "active"

      types = event_types()
      assert "invoice.paid" in types
      assert "invoice.payment_succeeded" in types

      updated = event_of_type("customer.subscription.updated")
      assert updated["data"]["object"]["status"] == "active"
      assert updated["data"]["previous_attributes"] == %{"status" => "incomplete"}
    end

    test "paying the invoice settles its payment intent and activates the subscription", %{
      invoice: invoice,
      subscription: subscription
    } do
      conn = request(:post, "/v1/invoices/#{invoice["id"]}/pay", %{})

      assert conn.status == 200
      paid = json_response(conn)
      assert paid["status"] == "paid"
      assert String.starts_with?(paid["charge"], "ch_")

      payment_intent = json_response(request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}))
      assert payment_intent["status"] == "succeeded"
      assert payment_intent["amount_received"] == 3000
      assert payment_intent["latest_charge"] == paid["charge"]

      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "active"
      assert length(json_response(request(:get, "/v1/charges", %{}))["data"]) == 1
    end

    test "paying out of band records no charge and still activates the subscription", %{
      invoice: invoice,
      subscription: subscription
    } do
      conn = request(:post, "/v1/invoices/#{invoice["id"]}/pay", %{"paid_out_of_band" => "true"})

      assert conn.status == 200
      assert json_response(conn)["status"] == "paid"

      payment_intent = json_response(request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}))
      assert payment_intent["status"] == "requires_payment_method"
      assert json_response(request(:get, "/v1/charges", %{}))["data"] == []
      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "active"
    end

    test "a declined first payment can be retried with a card that works", %{customer: customer, price: price} do
      declined =
        request(:post, "/v1/subscriptions", %{
          "customer" => customer["id"],
          "default_payment_method" => "pm_card_chargeDeclined",
          "items" => [%{"price" => price["id"]}]
        })
        |> json_response()

      assert declined["status"] == "incomplete"
      invoice = json_response(request(:get, "/v1/invoices/#{declined["latest_invoice"]}", %{}))

      conn =
        request(:post, "/v1/payment_intents/#{invoice["payment_intent"]}/confirm", %{"payment_method" => "pm_card_visa"})

      assert conn.status == 200
      assert json_response(conn)["status"] == "succeeded"

      retried = json_response(request(:get, "/v1/invoices/#{invoice["id"]}", %{}))
      assert retried["status"] == "paid"
      assert retried["attempt_count"] == 2
      assert json_response(request(:get, "/v1/subscriptions/#{declined["id"]}", %{}))["status"] == "active"
    end

    test "paying emits the payment intent's event with its charge, and counts the attempt", %{
      customer: customer,
      invoice: invoice
    } do
      capture_events(customer["id"])

      paid = json_response(request(:post, "/v1/invoices/#{invoice["id"]}/pay", %{"payment_method" => "pm_card_visa"}))

      assert paid["attempted"] == true
      assert paid["attempt_count"] == 1

      events = captured_events()
      names = Enum.map(events, &elem(&1, 0))
      assert names == ["charge.succeeded", "payment_intent.succeeded", "invoice.paid", "invoice.payment_succeeded"]

      {_name, succeeded, _invoice_then} = List.keyfind(events, "payment_intent.succeeded", 0)
      assert succeeded.latest_charge == paid["charge"]
      assert succeeded.payment_method == "pm_card_visa"
    end

    test "an invoice that is already paid cannot be paid again", %{invoice: invoice} do
      assert request(:post, "/v1/invoices/#{invoice["id"]}/pay", %{}).status == 200

      again = request(:post, "/v1/invoices/#{invoice["id"]}/pay", %{})

      assert again.status == 400
      assert json_response(again)["error"]["code"] == "invoice_already_paid"
      assert length(json_response(request(:get, "/v1/charges", %{}))["data"]) == 1
      assert Enum.count(event_types(), &(&1 == "invoice.paid")) == 1
    end

    test "paying after its payment intent was canceled charges a new one", %{
      invoice: invoice,
      subscription: subscription
    } do
      assert request(:post, "/v1/payment_intents/#{invoice["payment_intent"]}/cancel", %{}).status == 200

      paid = json_response(request(:post, "/v1/invoices/#{invoice["id"]}/pay", %{}))

      assert paid["status"] == "paid"
      refute paid["payment_intent"] == invoice["payment_intent"]

      replacement = json_response(request(:get, "/v1/payment_intents/#{paid["payment_intent"]}", %{}))
      assert replacement["status"] == "succeeded"
      assert replacement["latest_charge"] == paid["charge"]

      canceled = json_response(request(:get, "/v1/payment_intents/#{invoice["payment_intent"]}", %{}))
      assert canceled["status"] == "canceled"
      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "active"
    end

    test "capturing its payment intent pays the invoice", %{invoice: invoice, subscription: subscription} do
      payment_intent = invoice["payment_intent"]
      assert request(:post, "/v1/payment_intents/#{payment_intent}", %{"capture_method" => "manual"}).status == 200

      confirmed =
        request(:post, "/v1/payment_intents/#{payment_intent}/confirm", %{"payment_method" => "pm_card_visa"})
        |> json_response()

      assert confirmed["status"] == "requires_capture"
      assert json_response(request(:get, "/v1/invoices/#{invoice["id"]}", %{}))["status"] == "open"
      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "incomplete"

      assert request(:post, "/v1/payment_intents/#{payment_intent}/capture", %{}).status == 200

      assert json_response(request(:get, "/v1/invoices/#{invoice["id"]}", %{}))["status"] == "paid"
      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "active"
    end

    test "a payment intent for less than the invoice pays only that much", %{
      customer: customer,
      invoice: invoice,
      subscription: subscription
    } do
      small =
        request(:post, "/v1/payment_intents", %{
          "amount" => "100",
          "currency" => "usd",
          "customer" => customer["id"],
          "payment_method" => "pm_card_visa"
        })
        |> json_response()

      attach = request(:post, "/v1/invoices/#{invoice["id"]}/attach_payment", %{"payment_intent" => small["id"]})
      assert attach.status == 200

      assert request(:post, "/v1/payment_intents/#{small["id"]}/confirm", %{}).status == 200

      partly = json_response(request(:get, "/v1/invoices/#{invoice["id"]}", %{}))
      assert partly["status"] == "open"
      assert partly["amount_paid"] == 100
      assert partly["amount_remaining"] == 2900
      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "incomplete"
      refute "invoice.paid" in event_types()
    end

    test "a payment intent with no invoice changes no subscription", %{subscription: subscription} do
      conn =
        request(:post, "/v1/payment_intents", %{
          "amount" => "500",
          "confirm" => "true",
          "currency" => "usd",
          "payment_method" => "pm_card_visa"
        })

      assert conn.status == 200
      assert json_response(request(:get, "/v1/subscriptions/#{subscription["id"]}", %{}))["status"] == "incomplete"
    end
  end

  # Records, in emission order, the billing events for one customer's objects.
  # A handler attached with `:telemetry` is global, so events from tests running
  # at the same time arrive too and are filtered out by customer.
  defp capture_events(customer_id) do
    handler_id = "first-invoice-events-#{System.unique_integer([:positive])}"

    events =
      for {resource, names} <- [
            subscription: [:created],
            invoice: [:created, :finalized, :paid, :payment_succeeded, :payment_failed],
            payment_intent: [:created, :succeeded, :payment_failed],
            charge: [:succeeded, :failed]
          ],
          name <- names,
          do: [:paper_tiger, resource, name]

    :ok = :telemetry.attach_many(handler_id, events, &__MODULE__.forward_event/4, {self(), customer_id})
    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  @doc false
  def forward_event([:paper_tiger, resource, name], _measurements, %{object: object}, {test_pid, customer_id}) do
    if Map.get(object, :customer) == customer_id do
      # What a webhook consumer would find if it fetched the invoice the
      # subscription's event names, at the moment of that event.
      invoice_then =
        if resource == :subscription, do: Invoices.get(object.latest_invoice)

      send(test_pid, {:billing_event, "#{resource}.#{name}", object, invoice_then})
    end
  end

  defp captured_events(events \\ []) do
    receive do
      {:billing_event, name, object, invoice_then} -> captured_events([{name, object, invoice_then} | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defp event_types do
    request(:get, "/v1/events", %{"limit" => "100"})
    |> json_response()
    |> Map.fetch!("data")
    |> Enum.map(& &1["type"])
  end

  defp event_of_type(type) do
    request(:get, "/v1/events", %{"limit" => "100"})
    |> json_response()
    |> Map.fetch!("data")
    |> Enum.find(&(&1["type"] == type))
  end
end
