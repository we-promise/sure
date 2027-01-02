# Merges a "resolution_pending" placeholder into the listed security
# a later search found for its ticker. It runs after the resolving transaction
# commits, so records an import built in memory against the placeholder are
# already saved when their security row goes away.
class SecurityPlaceholderSettlementJob < ApplicationJob
  # Queues the merge once every open transaction has committed (as
  # ApplicationJob would defer it), within the rescue. Best-effort: the lookup
  # has its listed security and the caller's records are saved either way, so a
  # queue that cannot take the job is recorded for support rather than raised
  # into whoever commits. The placeholder stays "resolution_pending", so the
  # ticker's next such lookup queues the merge again.
  def self.enqueue(placeholder, security)
    ActiveRecord.after_all_transactions_commit do
      attempted_job = nil
      perform_later(placeholder.id, security.id) { |job| attempted_job = job }

      # As in ExchangeRate::BalanceRefresh.enqueue: some queue failures make
      # perform_later return false instead of raising, so the job says.
      if attempted_job && !attempted_job.successfully_enqueued?
        raise attempted_job.enqueue_error || ActiveJob::EnqueueError.new("SecurityPlaceholderSettlementJob was not enqueued")
      end
    rescue StandardError => e
      Rails.logger.error("Could not queue the settlement of security placeholder #{placeholder.id}: #{e.message}")
      Sentry.capture_exception(e)
      DebugLogEntry.capture(
        category: "security_resolution",
        level: "error",
        message: "Could not queue the settlement of a security placeholder: #{e.class} - #{e.message}",
        source: name,
        family: Current.family,
        metadata: { placeholder_id: placeholder.id, security_id: security.id, ticker: placeholder.ticker }
      )
    end
  end

  def perform(placeholder_id, security_id)
    placeholder = Security.find_by(id: placeholder_id)
    security = Security.find_by(id: security_id)
    return unless placeholder && security

    Security::Merger.new(from: placeholder, into: security).merge!(
      condition: ->(source) { source.exchange_operating_mic.presence.in?([ nil, security.exchange_operating_mic ]) && source.offline? && source.offline_reason == "resolution_pending" }
    )
  end
end
