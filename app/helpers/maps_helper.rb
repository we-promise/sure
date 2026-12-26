module MapsHelper
  # The points a map draws for located transaction entries.
  def map_points(entries)
    entries.map do |entry|
      {
        id: entry.id,
        lat: entry.location_lat.to_f,
        lng: entry.location_lng.to_f,
        name: entry.location_name,
        address: entry.location_address,
        transaction_name: entry.name,
        amount: entry.amount_money.format,
        value: entry.amount.to_f,
        currency: entry.currency,
        transaction_path: transaction_path(entry),
        date: entry.date.to_s
      }
    end
  end
end
