require "test_helper"

class Geocoding::NominatimClientTest < ActiveSupport::TestCase
  setup do
    @client = Geocoding::NominatimClient.new
    # Test env defaults to :null_store, which never actually caches. Swap in a
    # real store (matches the pattern used elsewhere for Rails.cache.fetch specs)
    # so the "cached" test below can verify a second call doesn't hit the network.
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
  end

  teardown do
    Rails.cache = @original_cache
  end

  test "search returns candidate places for a query" do
    VCR.use_cassette("nominatim/search_malaga") do
      results = @client.search("Malaga, Spain")

      assert_not_empty results
      first = results.first
      assert_in_delta 36.72, first.lat, 0.5
      assert_in_delta(-4.42, first.lng, 0.5)
      # Nominatim returns the Spanish spelling ("Málaga"); match either form.
      assert_match(/m.laga/i, first.display_name)
    end
  end

  test "search returns an empty array for a blank query" do
    assert_equal [], @client.search("")
    assert_equal [], @client.search(nil)
  end

  test "search returns an empty array when nothing matches" do
    VCR.use_cassette("nominatim/search_no_results") do
      results = @client.search("zzzzzznonexistentplacezzzzz")

      assert_equal [], results
    end
  end

  test "reverse returns the display name for coordinates" do
    VCR.use_cassette("nominatim/reverse_41_3851_2_1734") do
      result = @client.reverse(41.3851, 2.1734)

      assert_not_nil result
      assert_match(/barcelona/i, result.display_name)
    end
  end

  test "reverse returns the place's address at each level" do
    VCR.use_cassette("nominatim/reverse_41_3851_2_1734") do
      address = @client.reverse(41.3851, 2.1734).address

      assert_equal({ "city" => "Barcelona", "county" => "Barcelonès", "state" => "Catalunya", "country" => "España" }, address)
    end
  end

  test "address takes the region from a region-level lookup when the place names none" do
    stub_request(:get, /nominatim.openstreetmap.org\/reverse/)
      .with { |request| !request.uri.query.include?("zoom=") }
      .to_return(body: { lat: "35.695", lon: "139.702", display_name: "Kabukicho", address: { city: "Shinjuku", country: "Japan" } }.to_json)
    stub_request(:get, /nominatim.openstreetmap.org\/reverse.*zoom=5/)
      .to_return(body: { name: "Tokyo" }.to_json)

    assert_equal({ "city" => "Shinjuku", "state" => "Tokyo", "country" => "Japan" }, @client.address(35.695, 139.702))
  end

  test "a cache miss fails when the shared request slot stays busy" do
    Rails.cache.write(Geocoding::NominatimClient::SLOT_CACHE_KEY, true, expires_in: 1.minute)

    assert_raises(Geocoding::NominatimClient::RequestFailed) do
      Geocoding::NominatimClient.new(wait: 0).search("Malaga, Spain")
    end
  end

  test "a cache hit doesn't need the request slot" do
    VCR.use_cassette("nominatim/search_malaga") { @client.search("Malaga, Spain") }
    Rails.cache.write(Geocoding::NominatimClient::SLOT_CACHE_KEY, true, expires_in: 1.minute)

    assert_not_empty Geocoding::NominatimClient.new(wait: 0).search("Malaga, Spain")
  end

  test "search results are cached" do
    VCR.use_cassette("nominatim/search_malaga") do
      @client.search("Malaga, Spain")
    end

    # No cassette inserted for this call — if it hits the network, VCR raises.
    results = @client.search("Malaga, Spain")
    assert_not_empty results
  end

  test "reverse returns nil for coordinates with no match, instead of (0.0, 0.0)" do
    stub_request(:get, /nominatim.openstreetmap.org\/reverse/)
      .to_return(status: 200, body: '{"error":"Unable to geocode"}')

    assert_nil @client.reverse(0.0, 0.0)
  end

  test "search raises RequestFailed on a non-2xx response" do
    stub_request(:get, /nominatim.openstreetmap.org\/search/).to_return(status: 500, body: "")

    error = assert_raises(Geocoding::NominatimClient::RequestFailed) do
      @client.search("anywhere")
    end
    assert_match(/500/, error.message)
  end

  test "search raises RequestFailed when the connection itself fails" do
    stub_request(:get, /nominatim.openstreetmap.org\/search/).to_raise(SocketError)

    assert_raises(Geocoding::NominatimClient::RequestFailed) do
      @client.search("anywhere")
    end
  end

  test "search raises RequestFailed on a non-JSON response body" do
    stub_request(:get, /nominatim.openstreetmap.org\/search/).to_return(status: 200, body: "not json")

    assert_raises(Geocoding::NominatimClient::RequestFailed) do
      @client.search("anywhere")
    end
  end
end
