# frozen_string_literal: true

class SimplefinHoldingsApplyJob < ApplicationJob
  queue_as :default

  # Idempotently materializes holdings for a SimplefinAccount by reading
  # `raw_holdings_payload` and upserting Holding rows by (external_id) or
  # (security,date,currency) via the ProviderImportAdapter used by the
  # SimplefinAccount::Investments::HoldingsProcessor.
  #
  # Safe no-op when:
  # - the SimplefinAccount is missing
  # - there is no current linked Account
  # - the linked Account is not an Investment/Crypto
  # - there is no raw holdings payload
  def perform(simplefin_account_id)
    sfa = SimplefinAccount.find_by(id: simplefin_account_id)
    return unless sfa

    account = sfa.current_account
    return unless account
    return unless [ "Investment", "Crypto" ].include?(account.accountable_type)

    begin
      SimplefinAccount::Investments::HoldingsProcessor.new(sfa).process
      # This job is the tail of a sync, and the cached exchange rate note
      # currencies key on this column.
      account.family.touch(:latest_sync_activity_at) unless sfa.raw_holdings_payload.nil?
    rescue *SimplefinAccount::Investments::HoldingsProcessor::RETRYABLE_DATABASE_ERRORS
      raise
    rescue => e
      Rails.logger.warn("SimpleFin HoldingsApplyJob failed for SFA=#{sfa.id}: #{e.class} - #{e.message}")
    end
  end
end
