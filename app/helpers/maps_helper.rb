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
        value: entry.amount.to_f,
        currency: entry.currency,
        transaction_path: transaction_path(entry),
        date: entry.date.to_s
      }
    end
  end

  # Points at the same coordinates, which the map always draws as one
  # cluster, with their total kept per currency.
  def map_places(entries)
    entries.group_by { |entry| [ entry.location_lat.to_f, entry.location_lng.to_f ] }.map do |(lat, lng), place_entries|
      totals = place_entries.group_by(&:currency).map do |currency, same_currency|
        same_currency.sum(Money.new(0, currency), &:amount_money).format
      end

      { lat:, lng:, name: place_entries.first.location_name, points: map_points(place_entries), total: totals.join(" + ") }
    end
  end
end
