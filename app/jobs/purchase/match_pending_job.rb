# Keeps looking for the payment of forwarded orders: links one that has shown up since, refreshes
# the candidates of ambiguous ones (asking the user to pick when an order first gets several),
# and tells the user once when an order passes its deadline unpaid or unpicked. Unmatched orders
# keep being tried until MATCH_HORIZON_DAYS, for statements imported weeks later.
#
# The email is saved on the purchase as its pending_notification together with the change it
# reports, and cleared once queued, so one that couldn't be queued is queued by the next run.
class Purchase::MatchPendingJob < ApplicationJob
  queue_as :scheduled
  sidekiq_options lock: :until_executed, on_conflict: :log

  # Each is a PurchaseMailer action, sent while the purchase still has the status of that name.
  NOTIFICATIONS = %w[matched needs_matching unmatched].freeze

  def perform
    Purchase.email.where(pending_notification: NOTIFICATIONS).find_each { |purchase| notify(purchase) }
    Purchase.email.to_match
      .where(ordered_on: (Date.current - Purchase::MATCH_HORIZON_DAYS)..)
      .find_each { |purchase| process(purchase) }
  end

  private
    def process(purchase)
      outcome = purchase.with_match_lock do |result|
        next unless purchase.status.in?(Purchase::OPEN_STATUSES)

        was_needs_matching = purchase.needs_matching?
        # The payment found changed before it could be linked: a later run looks again before
        # the user is told anything.
        next if purchase.apply_match!(result) == :stale

        notification =
          if purchase.matched?
            "matched"
          elsif overdue?(purchase)
            status = purchase.needs_matching? ? "needs_matching" : "unmatched"
            purchase.update!(status:, unmatched_notified_at: Time.current)
            status
          elsif purchase.needs_matching? && !was_needs_matching
            "needs_matching"
          end
        purchase.update!(pending_notification: notification) if notification
        notification
      end
      notify(purchase) if outcome
    rescue StandardError => e
      log_failure(purchase, "Matching a purchase failed", e)
    end

    # Queues the purchase's pending email, unless its status has changed since (the user linked
    # or unlinked it meanwhile), and clears it. One that can't be queued stays for the next run.
    def notify(purchase)
      notification = purchase.pending_notification
      if purchase.status == notification
        PurchaseMailer.with(purchase:).public_send(notification).deliver_later
      end
      purchase.update!(pending_notification: nil)
    rescue StandardError => e
      log_failure(purchase, "Queueing a purchase email failed", e)
    end

    def log_failure(purchase, message, error)
      DebugLogEntry.capture(
        category: "purchase_inbox",
        level: "error",
        message: "#{message}: #{error.message}",
        source: self.class.name,
        family: purchase.family,
        user: purchase.user,
        metadata: { purchase_id: purchase.id, error_class: error.class.name }
      )
    end

    # Once per purchase: one unlinked after its notice goes back to awaiting_payment and isn't told
    # again. The deadline is a date in the family's time zone, as the order date is.
    def overdue?(purchase)
      (purchase.awaiting_payment? || purchase.needs_matching?) && purchase.unmatched_notified_at.nil? &&
        purchase.match_deadline_on.present? &&
        purchase.match_deadline_on < Time.current.in_time_zone(purchase.family.resolved_time_zone).to_date
    end
end
