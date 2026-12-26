class LocationAddressJob < ApplicationJob
  queue_as :low_priority

  # Lookups queue behind each other for the shared Nominatim slot; a busy
  # slot or a failed request is retried later rather than dropped.
  retry_on Geocoding::NominatimClient::RequestFailed, wait: :polynomially_longer, attempts: 10

  def perform(entry)
    return unless entry.located?

    lat, lng = entry.location_lat, entry.location_lng
    client = Geocoding::NominatimClient.new(language: entry.account.family.locale, wait: 30.seconds)
    address = client.reverse(lat, lng)&.address.presence

    # The pin may have moved while this waited; that move queued its own lookup.
    entry.reload
    return unless entry.location_lat == lat && entry.location_lng == lng

    # updated_at too, so caches keyed on entries (the Reports map) refresh.
    entry.update_columns(location_address: address, updated_at: Time.current)
  end
end
