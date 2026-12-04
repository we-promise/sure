require "test_helper"

class Zakat::MetalPricesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    @family = families(:dylan_family)
    ensure_tailwind_build
  end

  test "requires sign in" do
    get zakat_metal_prices_url
    assert_redirected_to new_session_url
  end

  test "index lists shared and own family prices only" do
    Zakat::MetalPrice.create!(metal: "gold", date: Date.current, price_per_gram: 70, currency: "USD", source: "yahoo_finance")
    Zakat::MetalPrice.create!(metal: "gold", date: Date.current, price_per_gram: 99, currency: "USD", source: "manual", family: families(:empty))
    sign_in @admin

    get zakat_metal_prices_url

    assert_response :success
    assert_includes response.body, "70.00"
    assert_not_includes response.body, "99.00"
  end

  test "an admin saves a manual price and the same day replaces it" do
    sign_in @admin
    params = { zakat_metal_price: { metal: "gold", date: Date.current, price_per_gram: 65.7, currency: @family.currency } }

    assert_difference -> { Zakat::MetalPrice.where(family: @family).count }, 1 do
      post zakat_metal_prices_url, params: params
    end
    assert_redirected_to zakat_metal_prices_url

    assert_no_difference -> { Zakat::MetalPrice.count } do
      post zakat_metal_prices_url, params: params.deep_merge(zakat_metal_price: { price_per_gram: 66 })
    end
    price = Zakat::MetalPrice.find_by!(family: @family, metal: "gold", date: Date.current)
    assert_equal 66, price.price_per_gram
    assert_equal "manual", price.source
  end

  test "a non-admin member cannot change family prices" do
    sign_in @member

    assert_no_difference -> { Zakat::MetalPrice.count } do
      post zakat_metal_prices_url, params: { zakat_metal_price: { metal: "gold", date: Date.current, price_per_gram: 1, currency: "USD" } }
    end
  end

  test "an admin cannot delete provider prices or another family's price" do
    shared = Zakat::MetalPrice.create!(metal: "gold", date: Date.current, price_per_gram: 70, currency: "USD", source: "yahoo_finance")
    other = Zakat::MetalPrice.create!(metal: "gold", date: Date.current, price_per_gram: 70, currency: "USD", source: "manual", family: families(:empty))
    sign_in @admin

    delete zakat_metal_price_url(shared)
    assert_response :not_found
    delete zakat_metal_price_url(other)
    assert_response :not_found
    assert Zakat::MetalPrice.exists?(shared.id)
    assert Zakat::MetalPrice.exists?(other.id)
  end
end
