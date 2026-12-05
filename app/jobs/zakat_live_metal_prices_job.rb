# Cron entry point for the live gold/silver refresh (every 5 minutes by
# default, see config/initializers/zakat.rb). Takes no arguments so the cron
# payload stays trivial; the work and its throttling live in
# ZakatMetalPricesSyncJob.
class ZakatLiveMetalPricesJob < ApplicationJob
  queue_as { ZakatMetalPricesSyncJob.queue }

  def perform
    ZakatMetalPricesSyncJob.new.perform(live: true)
  end
end
