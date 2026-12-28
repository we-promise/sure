# Settles open bonds whose maturity date has arrived (BondPosition#settle_if_matured!).
# One bond failing doesn't stop the others; it stays open for the next run.
class SettleMaturedBondPositionsJob < ApplicationJob
  queue_as :scheduled

  def perform(on: Date.current)
    BondPosition.open.where(maturity_date: ..on).includes(:account).find_each do |position|
      next unless position.settle_if_matured!(on:)

      position.account.sync_later(window_start_date: position.closed_on)
    rescue ActiveRecord::RecordNotFound
      # Deleted after this batch was loaded: nothing left to settle.
      next
    rescue StandardError => e
      report_failure(position, e)
    end
  end

  private
    def report_failure(position, error)
      Rails.logger.error("SettleMaturedBondPositionsJob failed for bond_position_id=#{position.id}: #{error.class}: #{error.message}")

      DebugLogEntry.capture(
        category: "background_jobs",
        level: "error",
        message: "Failed to settle a matured bond: #{error.class}",
        source: self.class.name,
        account: position.account,
        metadata: {
          bond_position_id: position.id,
          maturity_date: position.maturity_date,
          error_class: error.class.name,
          error_message: error.message.to_s.truncate(500)
        }
      )
    end
end
