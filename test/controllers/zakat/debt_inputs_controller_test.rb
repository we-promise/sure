require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::DebtInputsControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestData

  test "an asset ID cannot open a liability input" do
    user = users(:family_admin)
    enable_zakat_preview(user)
    sign_in user

    patch zakat_debt_input_path(accounts(:depository)), params: { zakat: { as_of: Date.current.to_s, revision: "0", ownership_share: "1" } }

    assert_response :not_found
    assert_not Zakat::Profile.exists?(user: user)
  end
end
