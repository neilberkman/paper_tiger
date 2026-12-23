defmodule PaperTiger.Resources.CouponTest do
  use PaperTiger.RouterCase, async: true, encoding: :form

  setup :checkout_paper_tiger

  describe "POST /v1/coupons" do
    test "generates an id when none is given" do
      conn = request(:post, "/v1/coupons", %{"duration" => "forever", "percent_off" => "25"})

      assert conn.status == 200
      coupon = json_response(conn)
      assert coupon["id"] =~ ~r/\A[A-Za-z0-9]{8}\z/

      retrieved = json_response(request(:get, "/v1/coupons/#{coupon["id"]}"))
      assert retrieved["percent_off"] == 25
    end

    test "keeps a caller-supplied id" do
      conn = request(:post, "/v1/coupons", %{"duration" => "forever", "id" => "SUMMER20", "percent_off" => "20"})

      assert conn.status == 200
      assert json_response(conn)["id"] == "SUMMER20"
    end

    test "defaults duration to once" do
      conn = request(:post, "/v1/coupons", %{"percent_off" => "10"})

      assert conn.status == 200
      assert json_response(conn)["duration"] == "once"
    end

    test "requires duration_in_months for a repeating coupon" do
      conn = request(:post, "/v1/coupons", %{"duration" => "repeating", "percent_off" => "10"})

      assert conn.status == 400
      assert json_response(conn)["error"]["message"] =~ "duration_in_months"
    end

    test "requires percent_off or amount_off" do
      conn = request(:post, "/v1/coupons", %{"duration" => "once"})

      assert conn.status == 400
      assert json_response(conn)["error"]["message"] =~ "percent_off or amount_off"
    end
  end
end
