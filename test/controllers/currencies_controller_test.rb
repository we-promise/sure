require "test_helper"

class CurrenciesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "should show currency" do
    get currency_url(id: "EUR", format: :json)
    assert_response :success
  end

  test "should show currency for lowercase iso code" do
    get currency_url(id: "usd", format: :json)
    assert_response :success
    assert_equal "USD", response.parsed_body["iso_code"]
  end

  test "should return not found for unknown currency" do
    get currency_url(id: "xyz", format: :json)
    assert_response :not_found
  end
end
