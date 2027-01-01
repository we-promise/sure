require "test_helper"

class TradeRepublicSessionTest < ActiveSupport::TestCase
  include TradeRepublicSessionTestHelper
  include NetHttpCaptureHelper

  test "builds a desktop device fingerprint with a current browser version" do
    session = Provider::TradeRepublicSession.new(phone_number: "+491701234567", pin: "1234")
    headers = session.login_headers
    payload = JSON.parse(Base64.strict_decode64(headers.fetch("X-TR-Device-Info")))

    assert_equal "Chrome", payload.fetch("browser")
    expected_browser_version = Provider::TradeRepublicSession::USER_AGENT[/Chrome\/([\d.]+)/, 1]
    assert_equal expected_browser_version, payload.fetch("browserVersion")
    assert_equal "Desktop", payload.fetch("device")
    assert_equal "desktop", payload.fetch("deviceType")
    assert payload.fetch("stableDeviceId").match?(/\A[0-9a-f]{128}\z/)
  end

  test "keeps the device identity stable across session instances" do
    first = Provider::TradeRepublicSession.new(phone_number: "+491701234567", pin: "1234")
    second = Provider::TradeRepublicSession.new(phone_number: "+491701234567", pin: "1234")

    first_device = JSON.parse(Base64.strict_decode64(first.login_headers.fetch("X-TR-Device-Info")))
    second_device = JSON.parse(Base64.strict_decode64(second.login_headers.fetch("X-TR-Device-Info")))

    assert_equal first_device.fetch("stableDeviceId"), second_device.fetch("stableDeviceId")
  end

  test "derives the device identity from the connection's device ID" do
    first = Provider::TradeRepublicSession.new(phone_number: "+491701234567", pin: "1234", device_id: "device-a")
    second = Provider::TradeRepublicSession.new(phone_number: "+491701234567", pin: "1234", device_id: "device-b")

    first_device = JSON.parse(Base64.strict_decode64(first.login_headers.fetch("X-TR-Device-Info")))
    second_device = JSON.parse(Base64.strict_decode64(second.login_headers.fetch("X-TR-Device-Info")))

    assert_equal Digest::SHA512.hexdigest("device-a"), first_device.fetch("stableDeviceId")
    assert_not_equal first_device.fetch("stableDeviceId"), second_device.fetch("stableDeviceId")
  end

  test "reads the session expiry from the tr_refresh token" do
    expires_at = Time.zone.parse("2026-10-16 20:45:58")

    assert_equal expires_at, Provider::TradeRepublicSession.expires_at(trade_republic_session_blob(expires_at: expires_at))
  end

  test "has no session expiry without a readable tr_refresh token" do
    assert_nil Provider::TradeRepublicSession.expires_at(nil)
    assert_nil Provider::TradeRepublicSession.expires_at(trade_republic_items(:configured_item).session_blob)
    assert_nil Provider::TradeRepublicSession.expires_at(JSON.generate("tr_refresh" => "not-a-jwt"))
    assert_nil Provider::TradeRepublicSession.expires_at(JSON.generate("tr_refresh" => "a.#{Base64.urlsafe_encode64("[]")}.c"))
  end

  test "session requests go through HTTPS_PROXY when HTTP_PROXY is unset" do
    stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session").to_return(status: 200, body: "{}")
    calls, connection = capture_net_http_new("api.traderepublic.com", 443)

    with_proxy_env(https: PROXY) { trade_republic_session.get("/api/v1/auth/web/session") }

    assert_equal [ [ "api.traderepublic.com", 443, "proxy.internal", 8888, nil, nil ] ], calls
    assert connection.use_ssl?
  end

  test "NO_PROXY=* sends session requests direct" do
    stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session").to_return(status: 200, body: "{}")
    calls, = capture_net_http_new("api.traderepublic.com", 443)

    with_proxy_env(https: PROXY, http: PROXY, no_proxy: "*") { trade_republic_session.get("/api/v1/auth/web/session") }

    assert_equal [ [ "api.traderepublic.com", 443, nil, nil, nil, nil ] ], calls
  end

  # Net::HTTP raises these from the proxy's CONNECT, before Trade Republic has answered.
  test "a proxy that refuses or drops the connection is a transient failure, not a login answer" do
    [
      Net::HTTPClientException.new("403 \"Forbidden\"", Net::HTTPForbidden.new("1.1", "403", "Forbidden")),
      Net::HTTPClientException.new("407 \"Proxy Authentication Required\"", Net::HTTPProxyAuthenticationRequired.new("1.1", "407", "Proxy Authentication Required")),
      Net::HTTPFatalError.new("502 \"Bad Gateway\"", Net::HTTPBadGateway.new("1.1", "502", "Bad Gateway")),
      Errno::ECONNREFUSED.new,
      EOFError.new("end of file reached"),
      OpenSSL::SSL::SSLError.new("certificate verify failed"),
      Net::HTTPBadResponse.new("wrong status line")
    ].each do |error|
      Net::HTTP.stubs(:start).raises(error)

      assert_raises(Provider::TradeRepublicClient::TransientProviderError, error.class.name) do
        trade_republic_session.get("/api/v1/auth/web/session")
      end
      # Any other path refreshes the session first, which must not count as done.
      assert_raises(Provider::TradeRepublicClient::TransientProviderError, error.class.name) do
        trade_republic_session.post("/api/v2/auth/web/login", body: {})
      end
    end
  end

  test "a request that times out while it is sent is a timeout" do
    Net::HTTP.stubs(:start).raises(Net::WriteTimeout)

    assert_raises(Provider::TradeRepublicClient::Timeout) { trade_republic_session.get("/api/v1/auth/web/session") }
  end

  test "a 401 from Trade Republic itself still comes back as its response" do
    stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session").to_return(status: 401)
    stub_request(:get, "https://api.traderepublic.com/api/v2/auth/account").to_return(status: 401)

    assert_equal "401", trade_republic_session.get("/api/v2/auth/account").code
  end

  private
    def trade_republic_session
      Provider::TradeRepublicSession.new(phone_number: "+491701234567", pin: "1234")
    end
end
