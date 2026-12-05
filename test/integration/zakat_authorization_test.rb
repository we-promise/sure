require "test_helper"
require_relative "../support/zakat_test_data"

class ZakatAuthorizationTest < ActionDispatch::IntegrationTest
  include ZakatTestData

  test "a read-only share permits private annotation until revocation" do
    ensure_tailwind_build
    user = users(:family_member)
    enable_zakat_preview(user)
    account = create_zakat_cash(users(:family_admin))
    share = account.account_shares.find_or_create_by!(user:) { |row| row.permission = "read_only" }
    date = (Date.current - 2).to_s
    sign_in user

    patch zakat_asset_input_path(account), params: { zakat: confirmed_zakat_cash.merge(as_of: date, revision: "0") }
    assert_response :see_other
    profile = Zakat::Profile.find_by!(user: user)
    assert_equal account.id, profile.asset_inputs.sole.account_id

    share.destroy!
    get zakat_assessment_path(date: date)
    assert_response :success
    assert_not_includes response.body, account.name
    assert_not_includes response.body, account.id

    [ account.id, create_zakat_cash(users(:empty)).id, SecureRandom.uuid ].each do |id|
      patch zakat_asset_input_path(id), params: { zakat: confirmed_zakat_cash.merge(as_of: date, revision: "1") }
      assert_response :not_found
    end
    assert_equal 1, profile.reload.input_revision
  end
end
