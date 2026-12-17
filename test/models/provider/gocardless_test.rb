require "test_helper"

class Provider::GocardlessTest < ActiveSupport::TestCase
  setup do
    @item = families(:empty).gocardless_items.create!(name: "Bank", secret_id: "test-id", secret_key: "test-key")
    @provider = @item.gocardless_provider
    @base = Provider::Gocardless::BASE_URL
    stub_request(:post, "#{@base}/api/v2/token/new/").to_return(status: 200, body: { access: "test-token", access_expires: 86400 }.to_json)
  end

  test "requests retain trailing slashes and reuse the stored access token" do
    endpoint = stub_request(:get, "#{@base}/api/v2/institutions/?country=gb")
      .with(headers: { "Authorization" => "Bearer test-token" }).to_return(status: 200, body: [].to_json)
    2.times { assert_equal [], @provider.get_institutions(country: "GB") }
    assert_requested endpoint, times: 2
    assert_requested :post, "#{@base}/api/v2/token/new/", times: 1
  end

  test "retries an unauthorized response once then raises an authentication error" do
    stub_request(:get, "#{@base}/api/v2/institutions/?country=gb").to_return(status: 401, body: "{}")
    assert_raises Provider::Gocardless::AuthenticationError do
      @provider.get_institutions(country: "GB")
    end
    assert_requested :get, "#{@base}/api/v2/institutions/?country=gb", times: 2
    assert_requested :post, "#{@base}/api/v2/token/new/", times: 2
  end

  test "maps quota exhaustion without retrying account requests" do
    stub_request(:get, "#{@base}/api/v2/accounts/account-1/balances/").to_return(status: 429, body: "{}")
    error = assert_raises Provider::Gocardless::GocardlessError do
      @provider.get_account_balances(account_id: "account-1")
    end
    assert error.rate_limited?
    assert_requested :get, "#{@base}/api/v2/accounts/account-1/balances/", times: 1
  end

  test "the token is stored encrypted on the item, a minute short of its lifetime" do
    stub_request(:get, "#{@base}/api/v2/institutions/?country=gb").to_return(status: 200, body: [].to_json)
    @provider.get_institutions(country: "GB")

    @item.reload
    assert_equal "test-token", @item.access_token
    assert_in_delta 86340.seconds.from_now, @item.access_token_expires_at, 5
    if GocardlessItem.encryption_ready?
      assert_not_equal "test-token", @item.read_attribute_before_type_cast(:access_token)
    end
  end

  test "an expired stored token is replaced" do
    @item.update_columns(access_token: "old-token", access_token_expires_at: 1.minute.ago)
    endpoint = stub_request(:get, "#{@base}/api/v2/institutions/?country=gb")
      .with(headers: { "Authorization" => "Bearer test-token" }).to_return(status: 200, body: [].to_json)

    @item.reload.gocardless_provider.get_institutions(country: "GB")

    assert_requested endpoint, times: 1
  end

  test "rotating the credentials clears the stored token" do
    @item.update_columns(access_token: "old-token", access_token_expires_at: 1.hour.from_now)
    @item.reload.update!(secret_key: "rotated-key")

    assert_nil @item.reload.access_token
  end

  test "error messages never carry the raw response body" do
    stub_request(:get, "#{@base}/api/v2/institutions/?country=gb").to_return(status: 400, body: { summary: "secret detail" }.to_json)
    error = assert_raises(Provider::Gocardless::GocardlessError) { @provider.get_institutions(country: "GB") }

    assert_not_includes error.message, "secret detail"
    assert_equal "secret detail", error.response_data[:summary]
  end
end
