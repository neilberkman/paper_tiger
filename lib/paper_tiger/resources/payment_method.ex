defmodule PaperTiger.Resources.PaymentMethod do
  @moduledoc """
  Handles PaymentMethod resource endpoints.

  ## Endpoints

  - POST   /v1/payment_methods      - Create payment method
  - GET    /v1/payment_methods/:id  - Retrieve payment method
  - POST   /v1/payment_methods/:id  - Update payment method
  - DELETE /v1/payment_methods/:id  - Delete payment method
  - GET    /v1/payment_methods      - List payment methods

  ## PaymentMethod Object

      %{
        id: "pm_...",
        object: "payment_method",
        created: 1234567890,
        type: "card",
        customer: "cus_...",
        metadata: %{},
        card: %{
          brand: "visa",
          last4: "4242",
          exp_month: 12,
          exp_year: 2025
        },
        billing_details: %{
          name: "John Doe",
          email: "john@example.com",
          phone: "+1234567890",
          address: %{
            country: "US",
            postal_code: "12345",
            state: "CA",
            city: "San Francisco",
            line1: "123 Main St",
            line2: nil
          }
        }
      }
  """

  import PaperTiger.Resource

  alias PaperTiger.Store.Customers
  alias PaperTiger.Store.PaymentMethods

  @doc """
  Creates a new payment method.

  ## Required Parameters

  - type - Payment method type ("card", "us_bank_account", etc.)

  ## Optional Parameters

  - id - Custom ID (must start with "pm_"). Useful for seeding deterministic data.
  - customer - Customer ID to associate with
  - metadata - Key-value metadata
  - card - Card details (when type=card)
  - billing_details - Billing address and contact info
  """
  @spec create(Plug.Conn.t()) :: Plug.Conn.t()
  def create(conn) do
    with {:ok, _params} <- validate_params(conn.params, [:type]),
         payment_method = build_payment_method(conn.params),
         {:ok, payment_method} <- PaymentMethods.insert(payment_method) do
      maybe_store_idempotency(conn, payment_method)

      payment_method
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :invalid_params, field} ->
        missing_param_response(conn, field)
    end
  end

  @doc """
  Retrieves a payment method by ID.
  """
  @spec retrieve(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def retrieve(conn, id), do: retrieve_response(conn, PaymentMethods, "payment_method", id)

  @doc """
  Updates a payment method.

  Note: PaymentMethods can only have limited fields updated.

  ## Updatable Fields

  - metadata
  - billing_details
  """
  @spec update(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def update(conn, id),
    do: update_response(conn, PaymentMethods, "payment_method", id, [:id, :object, :created, :type, :customer, :card])

  @doc """
  Deletes a payment method.

  Returns a deletion confirmation object.
  """
  @spec delete(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def delete(conn, id), do: delete_response(conn, PaymentMethods, "payment_method", id)

  @doc """
  Lists payment methods for a customer.

  Stripe API requires customer parameter for listing payment methods.

  ## Required Parameters

  - customer - Customer ID (required)

  ## Optional Parameters

  - limit - Number of items (default: 10, max: 100)
  - starting_after - Cursor for pagination
  - ending_before - Reverse cursor
  - type - Filter by payment method type
  """
  @spec list(Plug.Conn.t()) :: Plug.Conn.t()
  def list(conn) do
    pagination_opts = parse_pagination_params(conn.params)
    customer_id = get_string_param(conn.params, :customer)

    payment_methods = :customer |> PaymentMethods.find_by(customer_id) |> filter_by_type(conn.params)
    result = PaperTiger.List.paginate(payment_methods, Map.put(pagination_opts, :url, "/v1/payment_methods"))

    json_response(conn, 200, result)
  end

  @doc """
  Lists a customer's payment methods.

  GET /v1/customers/:customer/payment_methods

  `type` narrows the list to one payment method type.
  """
  @spec list_for_customer(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def list_for_customer(conn, customer_id) do
    case Customers.get(customer_id) do
      {:ok, _customer} ->
        url = "/v1/customers/#{customer_id}/payment_methods"

        :customer
        |> PaymentMethods.find_by(customer_id)
        |> filter_by_type(conn.params)
        |> PaperTiger.List.paginate(conn.params |> parse_pagination_params() |> Map.put(:url, url))
        |> then(&json_response(conn, 200, &1))

      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("customer", customer_id))
    end
  end

  @doc """
  Retrieves one of a customer's payment methods.

  GET /v1/customers/:customer/payment_methods/:payment_method

  A payment method attached to another customer, or to none, is reported as
  missing.
  """
  @spec retrieve_for_customer(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def retrieve_for_customer(conn, customer_id, id) do
    case PaymentMethods.get(id) do
      {:ok, %{customer: ^customer_id} = payment_method} ->
        payment_method
        |> maybe_expand(conn.params)
        |> then(&json_response(conn, 200, &1))

      _missing_or_not_owned ->
        error_response(conn, PaperTiger.Error.not_found("payment_method", id))
    end
  end

  defp filter_by_type(payment_methods, params) do
    case get_string_param(params, :type) do
      nil -> payment_methods
      type -> Enum.filter(payment_methods, &(&1.type == type))
    end
  end

  # Anything that is not a string or an atom (a nested map from `type[x]=y`,
  # say) is treated as absent.
  defp get_string_param(params, key) do
    case Map.get(params, key) do
      nil -> nil
      val when is_binary(val) -> val
      val when is_atom(val) -> Atom.to_string(val)
      _other -> nil
    end
  end

  @doc """
  Attaches a payment method to a customer.

  POST /v1/payment_methods/:id/attach

  Associates a payment method with a customer ID.
  """
  @spec attach(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def attach(conn, id) do
    with {:ok, customer_id} <- validate_customer_param(conn.params),
         {:ok, attached} <- attach_payment_method(id, customer_id) do
      :telemetry.execute([:paper_tiger, :payment_method, :attached], %{}, %{object: attached})

      attached
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("payment_method", id))

      {:error, :invalid_params} ->
        error_response(
          conn,
          PaperTiger.Error.invalid_request("Missing required parameter", "customer")
        )

      {:error, :payment_method_attached_elsewhere} ->
        error_response(
          conn,
          PaperTiger.Error.invalid_request(
            "This PaymentMethod is already attached to a different customer.",
            "payment_method"
          )
        )
    end
  end

  @doc """
  Detaches a payment method from a customer.

  POST /v1/payment_methods/:id/detach

  Removes the association between a payment method and a customer.
  """
  @spec detach(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def detach(conn, id) do
    with {:ok, payment_method} <- PaymentMethods.get(id),
         detached = detach_from_customer(payment_method),
         {:ok, detached} <- PaymentMethods.update(detached) do
      :telemetry.execute([:paper_tiger, :payment_method, :detached], %{}, %{object: detached})

      detached
      |> maybe_expand(conn.params)
      |> then(&json_response(conn, 200, &1))
    else
      {:error, :not_found} ->
        error_response(conn, PaperTiger.Error.not_found("payment_method", id))
    end
  end

  ## Private Functions

  @doc """
  Fetches a payment method, loading Stripe's test payment methods
  (`pm_card_visa` and the rest) the first time one of them is asked for.
  """
  @spec fetch(term()) :: {:ok, map()} | {:error, :not_found}
  def fetch(id) when is_binary(id) do
    with {:error, :not_found} <- PaymentMethods.get(id),
         true <- id in PaperTiger.TestTokens.payment_method_ids() do
      {:ok, _stats} = PaperTiger.TestTokens.load()
      PaymentMethods.get(id)
    else
      {:ok, payment_method} -> {:ok, payment_method}
      _not_found -> {:error, :not_found}
    end
  end

  def fetch(_id), do: {:error, :not_found}

  @payment_method_data_fields ~w(billing_details card metadata type)a

  @doc """
  Inserts the payment method a `payment_method_data` block describes, as the
  intent create and confirm endpoints accept in place of `payment_method`.
  The block arrives string-keyed, so it is read with `param/3`.
  """
  @spec create_from_data(map()) :: {:ok, map()} | {:error, :missing_payment_method}
  def create_from_data(payment_method_data) when is_map(payment_method_data) do
    if is_binary(param(payment_method_data, :type)) do
      params =
        for field <- @payment_method_data_fields,
            value = param(payment_method_data, field),
            !is_nil(value),
            into: %{},
            do: {field, value}

      params
      |> build_payment_method()
      |> Map.put(:us_bank_account, param(payment_method_data, :us_bank_account))
      |> PaymentMethods.insert()
    else
      {:error, :missing_payment_method}
    end
  end

  def create_from_data(_payment_method_data), do: {:error, :missing_payment_method}

  # Additional fields
  defp build_payment_method(params) do
    %{
      billing_details: Map.get(params, :billing_details),
      card: coerce_card_fields(Map.get(params, :card)),
      created: PaperTiger.now(),
      customer: Map.get(params, :customer),
      id: generate_id("pm", Map.get(params, :id)),
      livemode: false,
      metadata: Map.get(params, :metadata, %{}),
      object: "payment_method",
      type: Map.get(params, :type)
    }
  end

  defp coerce_card_fields(nil), do: nil

  defp coerce_card_fields(card) when is_map(card) do
    card
    |> maybe_coerce_int(:exp_month)
    |> maybe_coerce_int(:exp_year)
    |> maybe_coerce_int("exp_month")
    |> maybe_coerce_int("exp_year")
  end

  defp maybe_coerce_int(map, key) do
    case Map.get(map, key) do
      val when is_binary(val) ->
        case Integer.parse(val) do
          {int, _} -> Map.put(map, key, int)
          :error -> map
        end

      _ ->
        map
    end
  end

  defp validate_customer_param(params) do
    case Map.get(params, :customer) do
      nil -> {:error, :invalid_params}
      "" -> {:error, :invalid_params}
      customer_id -> {:ok, customer_id}
    end
  end

  defp attach_payment_method(id, customer_id) do
    if PaperTiger.TestTokens.test_payment_method_id?(id) do
      PaperTiger.TestTokens.materialize_payment_method(id, %{customer: customer_id})
    else
      with {:ok, payment_method} <- PaymentMethods.get(id) do
        attach_existing_to_customer(payment_method, customer_id)
      end
    end
  end

  defp attach_existing_to_customer(%{customer: nil} = payment_method, customer_id) do
    payment_method
    |> attach_to_customer(customer_id)
    |> PaymentMethods.update()
  end

  defp attach_existing_to_customer(%{customer: customer_id} = payment_method, customer_id), do: {:ok, payment_method}

  defp attach_existing_to_customer(_payment_method, _customer_id), do: {:error, :payment_method_attached_elsewhere}

  defp attach_to_customer(payment_method, customer_id) do
    %{payment_method | customer: customer_id}
  end

  defp detach_from_customer(payment_method) do
    %{payment_method | customer: nil}
  end
end
