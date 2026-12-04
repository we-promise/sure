namespace :zakat do
  desc "Fetch gold and silver prices for the zakat nisab. DAYS=730 by default"
  task backfill_prices: :environment do
    days = Integer(ENV.fetch("DAYS", "730"))
    counts = Zakat::MetalPrice.sync_from_provider(start_date: Date.current - days, end_date: Date.current)
    counts.each { |metal, count| puts "#{metal}: #{count} daily prices stored" }
  end
end
