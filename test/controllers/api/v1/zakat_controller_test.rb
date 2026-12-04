# frozen_string_literal: true

require "test_helper"

class Api::V1::ZakatControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    @user.api_keys.active.destroy_all

    @api_key = ApiKey.create!(
      user: @user,
      name: "Zakat read key",
      key: ApiKey.generate_secure_key,
      scopes: [ "read" ],
      source: "mobile"
    )
    Redis.new.del("api_rate_limit:#{@api_key.id}")
  end

  test "requires authentication" do
    get api_v1_zakat_url

    assert_response :unauthorized
  end

  test "is hidden from users who did not opt in to preview features" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get api_v1_zakat_url, headers: api_headers

    assert_response :forbidden
    assert_equal "feature_disabled", response.parsed_body.fetch("error")
  end

  test "reports missing metal prices instead of guessing a nisab" do
    ZakatMetalPrice.delete_all

    get api_v1_zakat_url, headers: api_headers

    assert_response :success
    body = response.parsed_body
    assert_equal "no_prices", body.fetch("status")
    assert_equal @user.family.primary_currency_code, body.fetch("currency")
    assert_nil body.fetch("nisab")
  end

  test "computes with the user's saved madhab and explains every line" do
    ZakatProfile.create!(user: @user, madhab: "hanafi")
    stub_gold_and_silver_prices

    get api_v1_zakat_url, headers: api_headers

    assert_response :success
    body = response.parsed_body
    assert_equal "hanafi", body.fetch("madhab")
    assert body.fetch("nisab").present?
    assert body.fetch("line_items").all? { |line| line.fetch("rule_id").present? }
    assert body.key?("in_kind")
  end

  test "a madhab parameter previews another school without saving it" do
    ZakatProfile.create!(user: @user, madhab: "hanafi")
    stub_gold_and_silver_prices

    get api_v1_zakat_url(madhab: "shafii", detail: "false"), headers: api_headers

    assert_response :success
    assert_equal "shafii", response.parsed_body.fetch("madhab")
    assert_not response.parsed_body.key?("line_items")
    assert_equal "hanafi", ZakatProfile.find_by(user: @user).reload.madhab
  end

  test "lens compares all five profiles over the same records" do
    stub_gold_and_silver_prices

    get lens_api_v1_zakat_url, headers: api_headers

    assert_response :success
    madhabs = response.parsed_body.fetch("columns").map { |column| column.fetch("madhab") }
    assert_equal Zakat::Profile::MADHABS.sort, madhabs.sort
  end

  test "rules lists every ruling with its sources" do
    get rules_api_v1_zakat_url, headers: api_headers

    assert_response :success
    rules = response.parsed_body.fetch("topics").flat_map { |topic| topic.fetch("options") }
    assert_includes rules.map { |rule| rule.fetch("id") }, "HAWL-HNF"
    assert rules.all? { |rule| rule.fetch("sources").any? }, "every rule cites at least one source"
  end

  private
    def api_headers
      { "X-Api-Key" => @api_key.plain_key }
    end

    def stub_gold_and_silver_prices
      currency = @user.family.primary_currency_code
      { "gold" => 80, "silver" => 1 }.each do |metal, price|
        ZakatMetalPrice.create!(
          family: @user.family, metal: metal, currency: currency, date: 2.years.ago.to_date,
          price_per_gram: price, source: ZakatMetalPrice::MANUAL_SOURCE
        )
      end
    end
end
