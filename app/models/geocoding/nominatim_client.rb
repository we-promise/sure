require "net/http"
require "json"
require "digest"

class Geocoding::NominatimClient
  extend SslConfigurable

  BASE_URL = "https://nominatim.openstreetmap.org"
  USER_AGENT = "Sure (self-hosted personal finance app; https://github.com/we-promise/sure)"
  CACHE_EXPIRY = 1.day

  # Nominatim's address keys for each level a place can be named at, most
  # specific first; countries name their levels differently.
  ADDRESS_LEVELS = {
    "city" => %w[city town village municipality hamlet],
    "county" => %w[county province],
    "state" => %w[state region],
    "country" => %w[country]
  }.freeze

  # Nominatim's usage policy allows at most one request per second from the
  # whole application, so cache misses share one slot across all workers.
  REQUEST_INTERVAL = 1.second
  SLOT_CACHE_KEY = "geocoding/nominatim/request_slot".freeze

  Result = Data.define(:lat, :lng, :display_name, :address) do
    def initialize(address: {}, **) = super
  end

  class RequestFailed < StandardError; end

  # language: names places in that language rather than the local one.
  # wait: how long a cache miss waits for the shared request slot.
  def initialize(language: nil, wait: 2.seconds)
    @language = language
    @wait = wait
  end

  # Forward geocoding: free-text query -> up to 5 candidate places.
  def search(query)
    return [] if query.blank?

    Rails.cache.fetch(cache_key("search", query), expires_in: CACHE_EXPIRY) do
      response = get("/search", q: query, format: "json", limit: 5)
      response.is_a?(Array) ? response.map { |place| to_result(place) } : []
    end
  end

  # Reverse geocoding: coordinates -> the single best display name.
  def reverse(lat, lng)
    Rails.cache.fetch(cache_key("reverse", "#{lat},#{lng},#{@language}"), expires_in: CACHE_EXPIRY) do
      response = get("/reverse", { lat: lat, lon: lng, format: "json", "accept-language": @language }.compact)
      # A 200 with no match at these coordinates looks like
      # {"error" => "Unable to geocode"}, not an empty body -- without this
      # check it maps straight to a bogus Result at (0.0, 0.0).
      response.present? && response["error"].blank? ? to_result(response) : nil
    end
  end

  # The place's address levels. Where the data names no county or state
  # (Tokyo's wards only carry a code for their prefecture), the state comes
  # from a region-level lookup instead.
  def address(lat, lng)
    address = reverse(lat, lng)&.address || {}
    return address if address.empty? || address.key?("county") || address.key?("state")

    region = Rails.cache.fetch(cache_key("region", "#{lat},#{lng},#{@language}"), expires_in: CACHE_EXPIRY) do
      get("/reverse", { lat: lat, lon: lng, zoom: 5, format: "json", "accept-language": @language }.compact)["name"]
    end
    region.present? && region != address["country"] ? address.merge("state" => region) : address
  end

  private

    def to_result(place)
      Result.new(
        lat: place["lat"].to_f,
        lng: place["lon"].to_f,
        display_name: place["display_name"],
        address: address_levels(place["address"] || {})
      )
    end

    def address_levels(address)
      ADDRESS_LEVELS.transform_values { |keys| address.values_at(*keys).compact.first }.compact
    end

    def cache_key(action, value)
      "geocoding/nominatim/#{action}/#{Digest::SHA256.hexdigest(value.to_s)}"
    end

    # Callers only need to rescue RequestFailed: every way this can fail --
    # a bad HTTP status, a connection that never completes, or a response
    # that isn't valid JSON -- collapses to the one error type here, so
    # callers don't each need their own list of network exception classes.
    def get(path, params)
      wait_for_request_slot

      uri = URI("#{BASE_URL}#{path}")
      uri.query = URI.encode_www_form(params)

      request = Net::HTTP::Get.new(uri)
      request["User-Agent"] = USER_AGENT

      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = 5
      http.read_timeout = 10
      http.verify_mode = self.class.net_http_verify_mode
      http.ca_file = self.class.ssl_ca_file if self.class.ssl_ca_file.present?

      response = http.start { |conn| conn.request(request) }

      raise RequestFailed, "Nominatim returned #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      JSON.parse(response.body)
    rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, Errno::ECONNREFUSED, JSON::ParserError => e
      raise RequestFailed, "Nominatim request failed: #{e.class}: #{e.message}"
    end

    def wait_for_request_slot
      deadline = Time.current + @wait
      until Rails.cache.write(SLOT_CACHE_KEY, true, unless_exist: true, expires_in: REQUEST_INTERVAL)
        raise RequestFailed, "Nominatim request slot busy" if Time.current >= deadline
        sleep 0.2
      end
    end
end
