# frozen_string_literal: true

require "test_helper"

class Provider::KoiosTest < ActiveSupport::TestCase
  STAKE_ADDRESS = "stake1uyuhhu0ucu5gfpar3fpc8mjx2zm4k5qlsfd7cavktulht0gep0qyf"

  test "defaults to the public Koios API, overridable by KOIOS_URL" do
    with_env_overrides("KOIOS_URL" => nil) do
      assert_equal Provider::Koios::DEFAULT_BASE_URL, Provider::Koios.base_url
    end

    with_env_overrides("KOIOS_URL" => "https://koios.example.test/api/v1/") do
      assert_equal "https://koios.example.test/api/v1", Provider::Koios.base_url
    end
  end

  test "reads without a token, and sends KOIOS_API_TOKEN as a bearer token when set" do
    with_env_overrides("KOIOS_URL" => nil, "KOIOS_API_TOKEN" => nil) do
      stub_account.with { |request| !request.headers.key?("Authorization") }

      assert_equal "42", Provider::Koios.new.account_balance(STAKE_ADDRESS)
    end

    with_env_overrides("KOIOS_URL" => nil, "KOIOS_API_TOKEN" => "secret") do
      stub_account.with(headers: { "Authorization" => "Bearer secret" })

      assert_equal "42", Provider::Koios.new.account_balance(STAKE_ADDRESS)
    end
  end

  test "a refused token is an API error" do
    with_env_overrides("KOIOS_URL" => nil, "KOIOS_API_TOKEN" => "bad") do
      stub_request(:post, "#{Provider::Koios::DEFAULT_BASE_URL}/account_info").with(query: hash_including({})).to_return(status: 403, body: "Malformed Auth Token")

      assert_raises(Provider::Koios::ApiError) { Provider::Koios.new.account_balance(STAKE_ADDRESS) }
    end
  end

  test "a token is never sent to a plain http endpoint" do
    with_env_overrides("KOIOS_URL" => "http://koios.example.test/api/v1", "KOIOS_API_TOKEN" => "secret") do
      assert_raises(Provider::Koios::ApiError) { Provider::Koios.new.account_balance(STAKE_ADDRESS) }
      assert_not_requested :post, /koios\.example\.test/
    end
  end

  test "a tokenless http endpoint stays usable" do
    with_env_overrides("KOIOS_URL" => "http://koios.example.test/api/v1", "KOIOS_API_TOKEN" => nil) do
      stub_request(:post, "http://koios.example.test/api/v1/account_info").with(query: hash_including({}))
        .to_return(status: 200, body: [ { stake_address: STAKE_ADDRESS, utxo: "1", rewards_available: "1" } ].to_json,
                   headers: { "Content-Type" => "application/json" })

      assert_equal "2", Provider::Koios.new.account_balance(STAKE_ADDRESS)
    end
  end

  test "a redirect to another origin is not followed, so the token cannot reach it" do
    with_env_overrides("KOIOS_URL" => nil, "KOIOS_API_TOKEN" => "secret") do
      stub_request(:post, "#{Provider::Koios::DEFAULT_BASE_URL}/account_info").with(query: hash_including({}))
        .to_return(status: 302, headers: { "Location" => "https://elsewhere.example.test/steal" })

      assert_raises(Provider::Koios::ApiError) { Provider::Koios.new.account_balance(STAKE_ADDRESS) }
      assert_not_requested :post, /elsewhere\.example\.test/
    end
  end

  private
    def stub_account
      stub_request(:post, "#{Provider::Koios::DEFAULT_BASE_URL}/account_info")
        .with(query: { select: "stake_address,utxo,rewards_available" })
        .to_return(status: 200, body: [ { stake_address: STAKE_ADDRESS, utxo: "40", rewards_available: "2" } ].to_json,
                   headers: { "Content-Type" => "application/json" })
    end
end
