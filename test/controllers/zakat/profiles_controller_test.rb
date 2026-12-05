require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::ProfilesControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestData

  test "stores and filters dated input while rejecting extra input keys" do
    user = users(:empty)
    enable_zakat_preview(user)
    sign_in user
    date = Date.current.to_s
    payload = { as_of: date, revision: "0", currency: "USD", silver_price_per_gram: "1.5",
      silver_quote_currency: "USD", silver_quote_on: date, silver_quote_source: "zakat-private-quote-sentinel" }

    patch zakat_profile_path, params: { zakat: payload.merge(profile_id: SecureRandom.uuid) }
    assert_response :bad_request
    assert_not Zakat::Profile.exists?(user: user)

    patch zakat_profile_path, params: { zakat: payload }
    assert_response :see_other
    assert_equal "[FILTERED]", request.filtered_parameters.fetch("zakat")
    assert_equal "zakat-private-quote-sentinel", Zakat::Profile.find_by!(user: user).date_inputs.sole.silver_quote_source
    assert_not_includes response.body, "zakat-private-quote-sentinel"
  end

  test "a guest cannot mutate Zakat metadata" do
    user = family_guest
    enable_zakat_preview(user)
    sign_in user
    patch zakat_profile_path, params: { zakat: { as_of: Date.current.to_s, revision: "0", currency: "USD" } }

    assert_redirected_to accounts_path
    assert_not Zakat::Profile.exists?(user: user)
  end
end
