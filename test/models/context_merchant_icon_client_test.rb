require "test_helper"

class ContextMerchantIconClientTest < ActiveSupport::TestCase
  API = "https://api.context.dev/v1/brand"
  ICON = "https://media.brand.dev/00000000-0000-4000-8000-000000000000.png"

  test "sends only the public domain and verifies the square PNG without forwarding credentials" do
    request = stub_request(:post, API).with(body: { type: "by_domain", domain: "linear.app" },
      headers: { "Authorization" => "Bearer test-only" }).to_return(profile)
    image = stub_request(:get, ICON).with { |req| !req.headers.key?("Authorization") }.to_return(png)

    assert_equal ICON, fetch
    assert_requested request, times: 1
    assert_requested image, times: 1
  end

  test "declines redirects, quotas, partial responses and unexpected domains or icons" do
    [
      { status: 302, headers: { "Location" => ICON } },
      { status: 429 }, { status: 503 }, profile(partial: true), profile(domain: "other.com"),
      profile(url: ICON + "?size=128"), profile(url: ICON.sub(".png", ".svg")),
      profile(url: ICON.sub(".dev/", ".dev.example/")), profile(width: 12), profile(width: 16, height: 16),
      profile.merge(body: "{"), profile.merge(body: " " * ContextMerchantIconClient::MAX_BYTES + profile[:body])
    ].each do |response|
      stub_request(:post, API).to_return(response)
      assert_nil fetch
    end
  end

  test "does not follow image redirects or store mislabeled, truncated or mismatched files" do
    stub_request(:post, API).to_return(profile)
    [
      { status: 302, headers: { "Location" => "https://example.com/" } },
      png.merge(headers: { "Content-Type" => "image/svg+xml" }), png.merge(body: png[:body][0, 32]),
      png.merge(body: file_fixture("profile_image.png").binread)
    ].each do |response|
      stub_request(:get, ICON).to_return(response)
      assert_nil fetch
    end
  end

  test "rejects corrupt pixel data even with a valid chunk checksum" do
    body = png[:body]
    offset = body.index("IDAT")
    length = body.byteslice(offset - 4, 4).unpack1("N")
    body[offset + 4, length] = "\0" * length
    body[offset + 4 + length, 4] = [ Zlib.crc32(body.byteslice(offset, length + 4)) ].pack("N")
    stub_request(:post, API).to_return(profile)
    stub_request(:get, ICON).to_return(png.merge(body: body))
    assert_nil fetch
  end

  test "timeouts never retry a credit-consuming request" do
    request = stub_request(:post, API).to_timeout
    assert_nil fetch
    assert_requested request, times: 1
  end

  private
    def fetch
      ContextMerchantIconClient.new.fetch("linear.app", "test-only")
    end

    def profile(domain: "linear.app", url: ICON, partial: false, width: 400, height: 400)
      icon = { url: url, width: width, height: height }
      body = { partial: partial, brand: { domain: domain, icon: { light: nil, dark: icon } } }
      { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
    end

    def png
      { status: 200, headers: { "Content-Type" => "image/png" }, body: file_fixture("square-placeholder.png").binread }
    end
end
