# Keeps looking for the payment of purchases still waiting for one until MATCH_HORIZON_DAYS, for
# statements imported weeks later.
class Purchase::MatchPendingJob < ApplicationJob
  queue_as :scheduled
  sidekiq_options lock: :until_executed, on_conflict: :log

  def perform
    Purchase.to_match
      .where(ordered_on: (Date.current - Purchase::MATCH_HORIZON_DAYS)..)
      .find_each { |purchase| process(purchase) }
  end

  private
    def process(purchase)
      purchase.with_match_lock do |result|
        purchase.apply_match!(result) if purchase.status.in?(Purchase::OPEN_STATUSES)
      end
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "purchases",
        level: "error",
        message: "Matching a purchase failed: #{e.message}",
        source: self.class.name,
        family: purchase.family,
        user: purchase.user,
        metadata: { purchase_id: purchase.id, error_class: e.class.name }
      )
    end
end
