# frozen_string_literal: true

class BunqAccount::Processor
  include BunqAccount::DataHelpers

  attr_reader :bunq_account

  def initialize(bunq_account)
    @bunq_account = bunq_account
  end

  def process
    account = bunq_account.current_account
    return unless account

    Rails.logger.info "BunqAccount::Processor - Processing account #{bunq_account.id} -> Sure account #{account.id}"

    anchor_balance = update_account_balance(account)

    # Process transactions
    transactions_count = bunq_account.raw_transactions_payload&.size || 0
    Rails.logger.info "BunqAccount::Processor - Transactions payload has #{transactions_count} items"

    transactions = nil
    if bunq_account.raw_transactions_payload.present?
      Rails.logger.info "BunqAccount::Processor - Processing transactions..."
      transactions = BunqAccount::Transactions::Processor.new(bunq_account).process
    else
      Rails.logger.warn "BunqAccount::Processor - No transactions payload to process"
    end

    # Anchor the reported balance AFTER importing, never before. The anchor is judged
    # against the imported ledger, so the transactions for this sync must already be
    # persisted when it is written. See Account::CurrentBalanceManager.
    account.set_current_balance(anchor_balance) if anchor_balance

    # Trigger immediate UI refresh so entries appear in the activity feed
    account.broadcast_sync_complete
    Rails.logger.info "BunqAccount::Processor - Broadcast sync complete for account #{account.id}"

    # The anchor is the provider's figure, so it stays correct even when a payment
    # fails — but reporting the account as successful would hide the missing row.
    # A failure only heals if someone looks, so it is carried out of here.
    {
      transactions_processed: transactions_count > 0,
      success: transactions.nil? || transactions[:success],
      transactions_failed: transactions&.dig(:failed).to_i
    }
  end

  private

    def update_account_balance(account)
      # Get balance from provider data
      balance = bunq_account.current_balance || 0

      # Banking sign convention:
      # - CreditCard and Loan accounts may need sign inversion
      # Provider returns negative for positive balance, so we negate it
      if account.accountable_type == "CreditCard" || account.accountable_type == "Loan"
        balance = -balance
      end

      Rails.logger.info "BunqAccount::Processor - Balance update: #{balance}"

      account.assign_attributes(
        balance: balance,
        cash_balance: balance,
        currency: bunq_account.currency || account.currency
      )
      account.save!

      # Returned to `process`, which anchors it once the import is done.
      balance
    end
end
