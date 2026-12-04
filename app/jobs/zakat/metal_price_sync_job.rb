class Zakat::MetalPriceSyncJob < ApplicationJob
  queue_as :scheduled

  # Re-fetches the last few days so a missed run or a late provider close is
  # filled in; existing rows are updated in place.
  def perform(days_back = 7)
    Zakat::MetalPrice.sync_from_provider(start_date: Date.current - days_back, end_date: Date.current)
  end
end
