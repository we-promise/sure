namespace :locations do
  desc "Look up the address of every pinned entry that doesn't have one yet"
  task backfill_addresses: :environment do
    entries = Entry.located.where(location_address: nil)
    entries.find_each { |entry| LocationAddressJob.perform_later(entry) }
    puts "Queued #{entries.count} address lookups"
  end
end
