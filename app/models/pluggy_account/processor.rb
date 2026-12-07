# frozen_string_literal: true

class PluggyAccount::Processor
  include PluggyAccount::DataHelpers

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  # Anchors a linked Pluggy account to the balance Pluggy reports, then imports
  # its transactions. Auth errors are re-raised so the importer/syncer can mark
  # the item for reconnect.
  def process
    return unless account.present?

    upsert_balance
    process_banking
  rescue Provider::Pluggy::AuthenticationError
    raise
  rescue => e
    Rails.logger.error "PluggyAccount::Processor - Failed for #{pluggy_account.id}: #{e.class} - #{e.message}"
    { error: e.message }
  end

  private

    def account
      @account ||= pluggy_account.current_account
    end

    # Upsert the linked Account's balance. A credit card's Pluggy balance is
    # the amount owed (positive; negative only after overpaying the bill), the
    # same convention as Sure's CreditCard balance, so it is kept as is. Loan
    # balances are negated to Sure's positive-owed convention.
    def upsert_balance
      balance = pluggy_account.current_balance || 0
      balance = -balance if account.accountable_type == "Loan"

      account.assign_attributes(
        balance: balance,
        cash_balance: balance,
        currency: pluggy_account.currency || account.currency
      )
      account.save!
      # Anchor the current-balance valuation so reverse sync reconciles correctly.
      account.set_current_balance(balance)
    end

    def process_banking
      transactions_count = pluggy_account.raw_transactions_payload&.size || 0
      if pluggy_account.raw_transactions_payload.present?
        PluggyAccount::Transactions::Processor.new(pluggy_account).process
      end
      account.broadcast_sync_complete
      { transactions: transactions_count > 0 }
    end
end
