# frozen_string_literal: true

require "test_helper"
require "ostruct"

class Api::V1::BalanceSheetControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @family = @user.family

    @user.api_keys.active.destroy_all

    @auth = ApiKey.create!(
      user: @user,
      name: "Test Read Key",
      scopes: [ "read" ],
      display_key: "test_ro_#{SecureRandom.hex(8)}",
      source: "mobile"
    )

    Redis.new.del("api_rate_limit:#{@auth.id}")
  end

  test "should require authentication" do
    get "/api/v1/balance_sheet"
    assert_response :unauthorized
  end

  test "should return balance sheet with net worth data" do
    get "/api/v1/balance_sheet", headers: api_headers(@auth)

    assert_response :success
    response_body = JSON.parse(response.body)

    assert response_body.key?("currency")
    assert response_body.key?("net_worth")
    assert response_body.key?("assets")
    assert response_body.key?("liabilities")

    %w[net_worth assets liabilities].each do |field|
      assert response_body[field].key?("amount"), "#{field} should have amount"
      assert response_body[field].key?("currency"), "#{field} should have currency"
      assert response_body[field].key?("formatted"), "#{field} should have formatted"
    end
  end

  test "a read stores a missing exchange rate but queues no balance refresh" do
    @family.accounts.create!(name: "EUR checking", balance: 1000, currency: "EUR", accountable: Depository.new)
    ExchangeRate.where(from_currency: "EUR").delete_all
    stub_exchange_rate_provider(from: "EUR", to: @family.currency, rate: 1.1)

    assert_difference -> { ExchangeRate.where(from_currency: "EUR").count }, 1 do
      get "/api/v1/balance_sheet", headers: api_headers(@auth)
    end

    assert_response :success
    assert_no_enqueued_jobs only: ExchangeRateBalanceRefreshJob
  end

  private

    def stub_exchange_rate_provider(from:, to:, rate:)
      provider = mock("fx")
      provider.stubs(:fetch_exchange_rate).returns(Provider::Response.new(
        success?: true, data: OpenStruct.new(from: from, to: to, date: Date.current, rate: rate), error: nil
      ))
      ExchangeRate.stubs(:provider).returns(provider)
      # A signed-in request with no provider key asks keyless Frankfurter directly.
      Provider::Frankfurter.stubs(:new).returns(provider)
    end

    def api_headers(auth)
      { "X-Api-Key" => auth.display_key }
    end
end
