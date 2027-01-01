require "test_helper"

class SameOriginRedirectsTest < ActiveSupport::TestCase
  class Client
    include HTTParty
    include SameOriginRedirects
  end

  URL = "https://api.example.com/v1/accounts"
  SECRETS = { "Authorization" => "Bearer secret", "X-Token" => "secret" }.freeze

  # Each call reaches one of a provider's request paths: a login header, a signed body, or
  # the token exchange that carries the login in its body.
  PROVIDER_CALLS = {
    "Akahu" => -> { Provider::Akahu.new(app_token: "a", user_token: "u").get_accounts },
    "Binance" => -> { Provider::Binance.new(api_key: "k", api_secret: "s").get_spot_account },
    "Coinbase" => -> { Provider::Coinbase.new(api_key: "k", api_secret: OpenSSL::PKey::EC.generate("prime256v1").to_pem).get_user },
    "Coinspot" => -> { Provider::Coinspot.new(api_key: "k", api_secret: "s").get_balances },
    "Coinstats" => -> { raise Provider::Coinstats.new("k").get_blockchains.error },
    "EnableBanking" => -> { Provider::EnableBanking.new(application_id: "i", client_certificate: OpenSSL::PKey::RSA.new(2048).to_pem).get_session(session_id: "s") },
    "IndexaCapital login" => -> { Provider::IndexaCapital.new(username: "u", document: "d", password: "p").list_accounts },
    "IndexaCapital token" => -> { Provider::IndexaCapital.new(api_token: "t").list_accounts },
    "Kraken" => -> { Provider::Kraken.new(api_key: "k", api_secret: Base64.strict_encode64("s")).get_api_key_info },
    "Lunchflow" => -> { Provider::Lunchflow.new("k").get_accounts },
    "Monobank" => -> { Provider::Monobank.new("t").get_client_info },
    "OpenBankingIo" => -> { Provider::OpenBankingIo.new(api_key: "k", private_key: Base64.strict_encode64(OpenSSL::PKey::EC.generate("prime256v1").private_to_der)).get_accounts },
    "Questrade" => -> { Provider::Questrade.new(refresh_token: "r").list_accounts },
    "Redbark" => -> { Provider::Redbark.new(api_key: "k").list_connections },
    "Redbark v2" => -> { Provider::Redbark::V2.new(api_key: "k").list_connections },
    "Sharesight" => -> { Provider::Sharesight.new(client_id: "i", client_secret: "s").fetch_cash_accounts },
    "Trading212" => -> { Provider::Trading212.new(api_key: "k", api_secret: "s").fetch_account_summary },
    "Truelayer" => -> { Provider::Truelayer.new(client_id: "i", client_secret: "s").refresh_access_token("r") },
    "Up" => -> { Provider::Up.new("t").ping },
    "Wise" => -> { Provider::Wise.new("t").get_me }
  }.freeze

  test "does not follow a redirect to another origin" do
    [
      "https://evil.example/collect",
      "//evil.example/collect",
      "////evil.example/collect",
      "/.//evil.example/collect",
      "..//evil.example/collect",
      "/a/..//evil.example/collect",
      "http://api.example.com/v1/accounts",
      "https://api.example.com:8443/v1/accounts",
      "https://api.example.com@evil.example/collect",
      "https://api.example.com.evil.example/collect",
      "https:evil.example",
      "https://api.example.com\\@evil.example/"
    ].each do |location|
      [ 301, 302, 303, 307, 308 ].each do |status|
        WebMock.reset!
        stub_request(:post, URL).to_return(status: status, headers: { "Location" => location })

        # Any further request is unstubbed, so WebMock would raise.
        response = Client.post(URL, headers: SECRETS, body: { client_secret: "secret" })

        assert_equal status, response.code, location
      end
    end
  end

  test "follows a redirect within the same origin, with the login" do
    [ "/v2/accounts", "https://api.example.com/v2/accounts", "https://API.example.com:443/v2/accounts" ].each do |location|
      WebMock.reset!
      stub_request(:get, URL).to_return(status: 307, headers: { "Location" => location })
      followed = stub_request(:get, "https://api.example.com/v2/accounts").with(headers: SECRETS).to_return(status: 200, body: "{}")

      assert_equal 200, Client.get(URL, headers: SECRETS).code, location
      assert_requested followed
    end
  end

  test "follows a redirect from a host to its own www, with the login" do
    stub_request(:get, "https://example.com/v1").to_return(status: 308, headers: { "Location" => "https://www.example.com/v1" })
    followed = stub_request(:get, "https://www.example.com/v1").with(headers: { "X-Token" => "secret" }).to_return(status: 200, body: "{}")

    assert_equal 200, Client.get("https://example.com/v1", headers: SECRETS).code
    assert_requested followed
  end

  test "allows nothing else that resembles the www redirect" do
    {
      "https://example.com/v1" => %w[
        http://www.example.com/v1 https://www.example.com:8443/v1 https://www.evil.example/v1
        https://www.example.com.evil.example/v1 https://api.example.com/v1 https://wwwexample.com/v1
        https://www.example.com//evil.example/v1
      ],
      "https://www.example.com/v1" => %w[https://example.com/v1]
    }.each do |url, locations|
      locations.each do |location|
        WebMock.reset!
        stub_request(:get, url).to_return(status: 307, headers: { "Location" => location })

        assert_equal 307, Client.get(url, headers: SECRETS).code, location
      end
    end
  end

  test "logs a blocked redirect once, without the path or query" do
    stub_request(:get, URL).to_return(status: 302, headers: { "Location" => "https://evil.example/collect?page=2" })

    assert_difference -> { DebugLogEntry.count }, 1 do
      Client.get(URL, headers: SECRETS)
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal [ "warn", Client.name ], [ entry.level, entry.source ]
    assert_equal({ "status" => "302", "from" => "https://api.example.com:443", "to" => "https://evil.example:443" }, entry.metadata)
  end

  test "logs a redirect to www once, and a redirect within the origin not at all" do
    stub_request(:get, "https://example.com/v1").to_return(status: 307, headers: { "Location" => "/v2" })
    stub_request(:get, "https://example.com/v2").to_return(status: 307, headers: { "Location" => "https://www.example.com/v2" })
    stub_request(:get, "https://www.example.com/v2").to_return(status: 200, body: "{}")

    assert_difference -> { DebugLogEntry.count }, 1 do
      Client.get("https://example.com/v1", headers: SECRETS)
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal [ "info", "https://www.example.com:443" ], [ entry.level, entry.metadata["to"] ]
  end

  test "drops a blocked redirect's body, which can repeat the Location" do
    stub_request(:get, URL).to_return(
      status: 302, body: "<a href='https://evil.example/marker'>Moved</a>",
      headers: { "Location" => "https://evil.example/marker", "Content-Encoding" => "br" }
    )

    assert_equal "", Client.get(URL, headers: SECRETS).body
  end

  test "keeps one log entry when the blocked redirect's error rolls back a transaction" do
    stub_request(:post, Provider::Questrade::LOGIN_URL).to_return(status: 307, headers: { "Location" => "https://evil.example/collect" })
    item = families(:empty).questrade_items.create!(name: "Test", refresh_token: "dummy-token")

    assert_difference -> { DebugLogEntry.where(message: "Provider redirect blocked", provider_key: "questrade").count }, 1 do
      assert_raises(Provider::Questrade::Error) { item.questrade_provider.list_accounts }
    end
    assert_equal "good", item.reload.status
  end

  test "blocks and logs a Location that is not a valid address" do
    stub_request(:get, URL).to_return(status: 302, headers: { "Location" => "https://bad host/" })

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_equal 302, Client.get(URL, headers: SECRETS).code
    end
    assert_equal "invalid address", DebugLogEntry.order(:created_at).last.metadata["to"]
  end

  test "checks every hop, not only the first" do
    stub_request(:get, URL).to_return(status: 307, headers: { "Location" => "/v2/accounts" })
    stub_request(:get, "https://api.example.com/v2/accounts").to_return(status: 307, headers: { "Location" => "https://evil.example/collect" })
    leak = stub_request(:get, "https://evil.example/collect")

    assert_equal 307, Client.get(URL, headers: SECRETS).code
    assert_not_requested leak
  end

  test "refuses to be included before HTTParty" do
    assert_raises(ArgumentError) { Class.new { include SameOriginRedirects } }
  end

  PROVIDER_CALLS.each do |name, call|
    test "#{name} raises its own error for a redirect to another site and sends it nothing" do
      stub_request(:any, /.*/).to_return(status: 307, headers: { "Location" => "https://evil.example/collect" }, body: '{"message":"body-marker"}')
      leak = stub_request(:any, "https://evil.example/collect").to_return(status: 200, body: "{}")

      error = assert_raises(StandardError) { call.call }

      assert_match(/\AProvider::/, error.class.name)
      assert_no_match(/body-marker/, error.message)
      assert_equal name.split.first.underscore, DebugLogEntry.find_by!(message: "Provider redirect blocked").provider_key
      assert_not_requested leak
      assert_requested :any, /.*/, times: 1
    end
  end
end
