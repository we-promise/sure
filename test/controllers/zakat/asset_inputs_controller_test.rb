require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::AssetInputsControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestData

  test "tampered component and balance parameters cannot become confirmations" do
    user = users(:family_admin)
    enable_zakat_preview(user)
    sign_in user

    patch zakat_asset_input_path(accounts(:depository)), params: { zakat: confirmed_zakat_cash.merge(
      as_of: Date.current.to_s, revision: "0", component_key: "asset_value", balance: "50000") }

    assert_response :bad_request
    assert_not Zakat::Profile.exists?(user: user)
  end
end
