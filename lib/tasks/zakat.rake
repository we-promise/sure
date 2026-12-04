namespace :zakat do
  desc "Fetch gold and silver prices for the zakat nisab. DAYS=730 by default"
  task backfill_prices: :environment do
    days = Integer(ENV.fetch("DAYS", "730"))
    counts = Zakat::MetalPrice.sync_from_provider(start_date: Date.current - days, end_date: Date.current)
    counts.each { |metal, count| puts "#{metal}: #{count} daily prices stored" }
  end
end

namespace :zakat do
  desc "Seed offline demo gold and silver prices (USD per gram) for the last two years. DAYS=730"
  task seed_prices: :environment do
    days = Integer(ENV.fetch("DAYS", "730"))
    start = Date.current - days
    now = Time.current

    # A smooth, deterministic path so the demo needs no network. Clearly
    # stored as manual rows; real prices come from zakat:backfill_prices.
    rows = (0..days).flat_map do |i|
      date = start + i
      progress = i.to_f / days
      wave = Math.sin(i / 23.0) * 0.02
      [
        { metal: "gold", price_per_gram: (75 + 55 * progress) * (1 + wave) },
        { metal: "silver", price_per_gram: (0.9 + 0.7 * progress) * (1 + wave) }
      ].map do |row|
        row.merge(date: date, currency: "USD", source: "manual", family_id: nil,
                  price_per_gram: row[:price_per_gram].round(6), created_at: now, updated_at: now)
      end
    end

    Zakat::MetalPrice.upsert_all(rows, unique_by: :idx_zakat_metal_prices_provider_unique,
                                       update_only: %i[price_per_gram])
    puts "Seeded #{rows.size} demo prices from #{start} to #{Date.current}"
  end
end
