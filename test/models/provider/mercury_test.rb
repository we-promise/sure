require "test_helper"

class Provider::MercuryTest < ActiveSupport::TestCase
  def setup
    @provider = Provider::Mercury.new("test_token", base_url: "https://api-sandbox.mercury.com/api/v1")
  end

  test "initializes with token and default base_url" do
    provider = Provider::Mercury.new("my_token")
    assert_equal "my_token", provider.token
    assert_equal "https://api.mercury.com/api/v1", provider.base_url
  end

  test "initializes with custom base_url" do
    assert_equal "test_token", @provider.token
    assert_equal "https://api-sandbox.mercury.com/api/v1", @provider.base_url
  end

  test "refuses a base_url off the allow-list instead of sending the token there" do
    [ "https://evil.example.com/api/v1", "https://169.254.169.254/api/v1", "http://api.mercury.com/api/v1" ].each do |base_url|
      assert_raises(ArgumentError, base_url) { Provider::Mercury.new("test_token", base_url: base_url) }
    end
  end

  # HTTParty resends caller-supplied headers on a redirect; its host-change
  # protection only covers basic_auth. The credential lives in a custom header
  # here, so a redirect off the allow-listed host would carry it along.
  test "does not follow a redirect off the allow-listed host with the credential" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 302, headers: { "Location" => "https://evil.example/collect" })
    leak = stub_request(:get, "https://evil.example/collect").to_return(status: 200, body: "{}")

    assert_raises(Provider::Mercury::MercuryError) { @provider.get_accounts }
    assert_not_requested leak
  end

  test "MercuryError includes error_type" do
    error = Provider::Mercury::MercuryError.new("Test error", :unauthorized)
    assert_equal "Test error", error.message
    assert_equal :unauthorized, error.error_type
  end

  test "MercuryError defaults error_type to unknown" do
    error = Provider::Mercury::MercuryError.new("Test error")
    assert_equal :unknown, error.error_type
  end

  test "get_accounts merges credit accounts from /credit with default name and kind credit" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(
        status: 200,
        body: {
          accounts: [
            { id: "dep_1", name: "Checking", status: "active", type: "checking", kind: "checking", currentBalance: 5000.0 }
          ]
        }.to_json
      )

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(
        status: 200,
        body: {
          creditAccounts: [
            { id: "cred_1", status: "active", currentBalance: -250.5, availableBalance: 9749.5 }
          ]
        }.to_json
      )

    result = @provider.get_accounts
    accounts = result[:accounts]

    assert_equal 2, accounts.length
    assert_equal "dep_1", accounts[0][:id]

    credit = accounts[1]
    assert_equal "cred_1", credit[:id]
    assert_equal "Mercury Credit", credit[:name]
    assert_equal "credit", credit[:kind]
    assert_equal(-250.5, credit[:currentBalance])
  end

  test "get_accounts ignores 403 from /credit so depository sync keeps working" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(
        status: 200,
        body: {
          accounts: [
            { id: "dep_1", name: "Checking", status: "active", type: "checking", kind: "checking", currentBalance: 1000.0 }
          ]
        }.to_json
      )

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(status: 403, body: { errors: { message: "Forbidden" } }.to_json)

    result = @provider.get_accounts
    assert_equal [ "dep_1" ], result[:accounts].map { |a| a[:id] }
  end

  test "get_accounts handles empty /credit responses safely" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(
        status: 200,
        body: {
          accounts: [
            { id: "dep_1", name: "Checking", status: "active", type: "checking", kind: "checking", currentBalance: 1000.0 }
          ]
        }.to_json
      )

    [ { creditAccounts: [] }, { accounts: [] }, {} ].each do |empty_body|
      stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
        .to_return(status: 200, body: empty_body.to_json)

      result = @provider.get_accounts
      assert_equal [ "dep_1" ], result[:accounts].map { |a| a[:id] }
    end
  end

  test "get_accounts replaces blank credit account name and preserves non-blank name" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [] }.to_json)

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(
        status: 200,
        body: {
          creditAccounts: [
            { id: "cred_blank", name: "   ", status: "active", currentBalance: -10.0 },
            { id: "cred_named", name: "Founder Card", status: "active", currentBalance: -20.0 }
          ]
        }.to_json
      )

    accounts = @provider.get_accounts[:accounts]
    assert_equal [ "Mercury Credit", "Founder Card" ], accounts.map { |a| a[:name] }
  end

  test "get_accounts keeps depository accounts when /credit returns 500 or 429 and records last_credit_error" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(
        status: 200,
        body: { accounts: [ { id: "dep_1", name: "Checking", status: "active", type: "checking" } ] }.to_json
      )

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(status: 500, body: "Internal Server Error")

    result = @provider.get_accounts
    assert_equal [ "dep_1" ], result[:accounts].map { |a| a[:id] }
    assert_equal :fetch_failed, @provider.last_credit_error[:error_type]
  end

  test "get_accounts still raises unauthorized if /credit returns 401" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [] }.to_json)

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(status: 401, body: { errors: { message: "Expired" } }.to_json)

    err = assert_raises(Provider::Mercury::MercuryError) { @provider.get_accounts }
    assert_equal :unauthorized, err.error_type
  end

  test "get_accounts records transient error status for 429/500 and clears on 403/404" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [] }.to_json)
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(status: 500, body: { errors: { message: "Server Error" } }.to_json)

    @provider.get_accounts
    assert @provider.credit_fetch_transient_error?

    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(status: 403, body: { errors: { message: "Forbidden" } }.to_json)

    @provider.get_accounts
    assert_not @provider.credit_fetch_transient_error?
  end

  test "get_accounts resets last_credit_error when /credit recovers from 500 to 200" do
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/accounts")
      .to_return(status: 200, body: { accounts: [] }.to_json)
    stub_request(:get, "https://api-sandbox.mercury.com/api/v1/credit")
      .to_return(
        { status: 500, body: { errors: { message: "Server Error" } }.to_json },
        { status: 200, body: { creditAccounts: [ { id: "cred_1", name: "Mercury Credit", status: "active", currentBalance: -120.0 } ] }.to_json }
      )

    @provider.get_accounts
    assert @provider.credit_fetch_transient_error?

    result = @provider.get_accounts
    assert_nil @provider.last_credit_error
    assert_not @provider.credit_fetch_transient_error?
    assert_equal [ "cred_1" ], result[:accounts].map { |a| a[:id] }
  end
end
