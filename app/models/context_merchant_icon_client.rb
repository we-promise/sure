require "json"
require "net/http"
require "timeout"
require "zlib"

# Core Brand returns hosted assets. Logo Link requires a different credential.
class ContextMerchantIconClient
  PNG_URL = %r{\Ahttps://media\.brand\.dev/[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\.png\z}
  MAX_BYTES = 512 * 1024

  def fetch(domain, key)
    return unless key.is_a?(String) && key.match?(/\A[!-~]+\z/)

    Timeout.timeout(25) do
      request = Net::HTTP::Post.new("/v1/brand")
      request["Authorization"] = "Bearer #{key}"
      request["Content-Type"] = "application/json"
      request.body = JSON.generate(type: "by_domain", domain: domain)
      raw = receive("api.context.dev", request, "application/json")
      next unless raw

      result = JSON.parse(raw, max_nesting: 32)
      next unless result.is_a?(Hash) && result["partial"] == false

      brand = result["brand"]
      next unless brand.is_a?(Hash) && brand["domain"] == domain && !brand["is_nsfw"]

      icons = brand["icon"]
      next unless icons.is_a?(Hash)

      icon = icons.values_at("light", "dark").find { |item| suitable?(item) }
      next unless icon

      # Do not forward the API key to the image host or follow redirects.
      image = receive("media.brand.dev", Net::HTTP::Get.new(URI(icon["url"]).path), "image/png")
      icon["url"] if image && valid_png?(image, icon["width"])
    end
  rescue JSON::ParserError, EncodingError, Timeout::Error, IOError, SocketError, SystemCallError,
    OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::ProtocolError
    nil
  end

  private
    def suitable?(item)
      item.is_a?(Hash) && item["url"].is_a?(String) && item["url"].ascii_only? && PNG_URL.match?(item["url"]) &&
        item["width"].is_a?(Integer) && item["width"].between?(17, 2048) && item["height"].eql?(item["width"])
    end

    def valid_png?(body, size)
      body.bytesize >= 57 && body.start_with?("\x89PNG\r\n\x1a\n\0\0\0\rIHDR".b) &&
        body.byteslice(16, 8).unpack("NN") == [ size, size ] &&
        Zlib.crc32(body.byteslice(12, 17)) == body.byteslice(29, 4).unpack1("N") &&
        body.end_with?("\0\0\0\0IEND\xAEB`\x82".b)
    end

    def receive(host, request, type)
      http = Net::HTTP.new(host, 443, nil)
      http.use_ssl = true
      http.max_retries = 0
      http.open_timeout = 4
      http.read_timeout = 12
      http.write_timeout = 4
      request["Accept-Encoding"] = "identity"
      body = +"".b
      http.request(request) do |response|
        return unless response.code == "200" && response.content_type == type
        return unless [ nil, "identity" ].include?(response["Content-Encoding"])
        return if response["Content-Length"].to_i > MAX_BYTES

        response.read_body do |chunk|
          return if body.bytesize + chunk.bytesize > MAX_BYTES

          body << chunk
        end
      end
      body
    end
end
