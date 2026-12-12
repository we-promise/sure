class SettleMaturedBondLotsJob < ApplicationJob
  queue_as :scheduled

  def perform(on: Date.current)
    errors = []

    BondPosition.open
      .where(auto_close_on_maturity: true)
      .where("maturity_date <= ?", on)
      .includes(:account)
      .find_each do |position|
        position.settle_if_matured!(on:)
      rescue ActiveRecord::RecordNotFound
        # Deleted after this batch was loaded: nothing left to settle.
        next
      rescue StandardError => e
        Rails.logger.error(
          "SettleMaturedBondLotsJob failed for bond_position_id=#{position.id} account_id=#{position.account.id}: #{e.class}: #{e.message}"
        )
        errors << e
      end

    raise errors.first if errors.any?
  end
end
