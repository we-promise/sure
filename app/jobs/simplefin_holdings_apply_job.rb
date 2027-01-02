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
  def perform(simplefin_account_id, refresh_lots: false)
    sfa = SimplefinAccount.find_by(id: simplefin_account_id)
    return unless sfa

    account = sfa.current_account
    return unless account
    return unless [ "Investment", "Crypto" ].include?(account.accountable_type)

    begin
      security_ids = SimplefinAccount::Investments::HoldingsProcessor.new(sfa).process
    rescue *SimplefinAccount::Investments::HoldingsProcessor::RETRYABLE_DATABASE_ERRORS
      raise
    rescue => e
      Rails.logger.warn("SimpleFin HoldingsApplyJob failed for SFA=#{sfa.id}: #{e.class} - #{e.message}")
      return
    end
    return if sfa.raw_holdings_payload.nil?

    # A settings edit has no following account sync to restate opening lots.
    # Other providers may have older snapshots that this one cannot replace.
    if refresh_lots && security_ids.present?
      strategy = account.linked? ? :reverse : :forward
      Balance::Materializer.new(account, strategy: strategy, security_ids: security_ids).materialize_balances
      Account::Syncer.new(account).apply_provider_balance_overrides
    end

    # The cached exchange rate note keys on this column.
    account.family.touch(:latest_sync_activity_at)
  end
end
