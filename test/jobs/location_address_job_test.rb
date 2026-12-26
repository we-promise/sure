require "test_helper"

class LocationAddressJobTest < ActiveJob::TestCase
  setup do
    @entry = entries(:transaction)
    @entry.update_columns(location_lat: 41.3851, location_lng: 2.1734, location_address: nil)
  end

  test "stores the address at the pin, named in the family's language" do
    result = Geocoding::NominatimClient::Result.new(lat: 41.3851, lng: 2.1734, display_name: "Barcelona", address: { "city" => "Barcelona", "country" => "Spain" })
    client = mock
    client.expects(:reverse).with(41.3851.to_d, 2.1734.to_d).returns(result)
    Geocoding::NominatimClient.expects(:new).with(language: @entry.account.family.locale, wait: 30.seconds).returns(client)

    LocationAddressJob.perform_now(@entry)

    assert_equal({ "city" => "Barcelona", "country" => "Spain" }, @entry.reload.location_address)
  end

  test "leaves a pin that moved during the lookup for its own lookup" do
    result = Geocoding::NominatimClient::Result.new(lat: 41.3851, lng: 2.1734, display_name: "Barcelona", address: { "city" => "Barcelona" })
    client = mock
    client.expects(:reverse).with do
      Entry.where(id: @entry.id).update_all(location_lat: 36.72, location_lng: -4.42)
      true
    end.returns(result)
    Geocoding::NominatimClient.stubs(:new).returns(client)

    LocationAddressJob.perform_now(@entry)

    assert_nil @entry.reload.location_address
  end
end
