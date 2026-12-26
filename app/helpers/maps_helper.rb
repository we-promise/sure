module MapsHelper
  # The points a map draws for located transaction entries.
  def map_points(entries)
    entries.map do |entry|
      {
        id: entry.id,
        lat: entry.location_lat.to_f,
        lng: entry.location_lng.to_f,
        name: entry.location_name,
        transaction_name: entry.name,
        amount: entry.amount_money.format,
        date: entry.date.to_s,
        transaction_path: transaction_path(entry)
      }
    end
  end
end
