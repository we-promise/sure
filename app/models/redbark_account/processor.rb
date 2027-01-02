# frozen_string_literal: true

class RedbarkAccount::Processor
  include RedbarkAccount::DataHelpers

  attr_reader :redbark_account, :as_of

  # `as_of` is the sync's own date, injected by the caller rather than read
  # here: a detected rate change is keyed by it (we-promise/sure#3891).
  def initialize(redbark_account, as_of: Date.current)
    @redbark_account = redbark_account
    @as_of = as_of
  end

  def process
    account = redbark_account.current_account
    return unless account

    Rails.logger.info "RedbarkAccount::Processor - Processing account #{redbark_account.id} -> Sure account #{account.id}"

    # Capture the reading's date before the import can cross midnight.
    date = Date.current

    # Update account balance FIRST (before processing transactions/holdings/activities)
    anchor_balance = update_account_balance(account)

    # Process transactions
    transactions_count = redbark_account.raw_transactions_payload&.size || 0
    Rails.logger.info "RedbarkAccount::Processor - Transactions payload has #{transactions_count} items"

    transactions_ok = true
    if redbark_account.raw_transactions_payload.present?
      Rails.logger.info "RedbarkAccount::Processor - Processing transactions..."
      transactions_ok = RedbarkAccount::Transactions::Processor.new(redbark_account).process[:success]
    else
      Rails.logger.warn "RedbarkAccount::Processor - No transactions payload to process"
    end

    if anchor_balance
      account.set_current_balance(
        anchor_balance,
        date: date,
        reuse_explained_anchor: transactions_ok,
        apply_provider_adjustment: true
      )
    end

    # A loan's rate, read from what the bank reported. After transactions, so a
    # failure here cannot cost the user their entries; a raise would be caught
    # by RedbarkItem#process_accounts and logged per account.
    RedbarkAccount::LoanDetailsProcessor.new(redbark_account, as_of: as_of).process
    # A card's APR, filled only where blank.
    RedbarkAccount::CreditCardDetailsProcessor.new(redbark_account, as_of: as_of).process
    update_credit_limit(account, anchor_balance)

    # Trigger immediate UI refresh so entries appear in the activity feed
    account.broadcast_sync_complete
    Rails.logger.info "RedbarkAccount::Processor - Broadcast sync complete for account #{account.id}"

    { transactions_processed: transactions_count > 0 }
  end

  private

    # A Fiskil card's limit is what it owes plus what it can still spend, as
    # Fiskil reports them. CDR defines currentBalance as the balance owing at
    # this time and availableBalance as the funds available for transfer, and
    # does not say whether availableBalance nets pending charges, so the sum
    # is unverified while a charge is pending. Plaid documents a credit
    # account's available balance as the limit less the current balance and
    # any pending outflows, so its sum falls short while a charge is pending.
    # A blank or unrecognised provider's sign convention is unconfirmed.
    # Neither gets a limit, and a limit Redbark wrote on such a card is
    # cleared. `owed` is the balance update_account_balance already
    # normalised, positive when owing and negative when in credit. The sum is
    # rounded to the column's cents, so the stored limit and its enrichment
    # row agree. Written through enrich_attribute, so a limit the user set by
    # hand is kept; an unlocked one follows every sync. A refused save is
    # logged once per window and undone in memory.
    def update_credit_limit(account, owed)
      return unless account.accountable_type == "CreditCard"

      card = account.accountable
      return unless card

      if redbark_account.provider.presence&.downcase == "fiskil"
        available = redbark_account.available_balance
        # With nothing available the sum is only the debt: a card at, over or
        # frozen below its limit all report 0, so the stored limit is kept.
        return if owed.nil? || available.nil? || available.zero?

        limit = (owed + available).round(2)
        return unless limit.positive?
      else
        return unless redbark_wrote_limit?(card)

        limit = nil
      end

      return if card.enrich_attribute(:credit_limit, limit, source: "redbark")
      # Unchanged after a false return means no save was attempted.
      return unless card.credit_limit_changed?

      RedbarkAccount::CreditCardDetailsProcessor.warn_once(
        "Redbark credit limit not saved: the card failed validation",
        source: self.class.name,
        family: redbark_account.redbark_item&.family,
        key: { redbark_account_id: redbark_account.id },
        account_provider: redbark_account.account_provider,
        credit_limit: limit,
        errors: card.errors.full_messages
      )
      card.restore_attributes([ "credit_limit" ])
      card.errors.clear
    end

    # The card's limit is still the value Redbark last wrote, compared in cents.
    def redbark_wrote_limit?(card)
      return false if card.credit_limit.nil?

      written = card.data_enrichments.find_by(attribute_name: "credit_limit", source: "redbark")&.value
      written.present? && BigDecimal(written.to_s).round(2) == card.credit_limit
    end

    def update_account_balance(account)
      # No balance was read for a closed account, and writing the stored one as
      # today's would undo a correction the user made. Its stored transactions
      # are still processed: an earlier sync may have stopped before them.
      return if redbark_account.unavailable_upstream?

      balance = redbark_account.current_balance

      # A nil current_balance means no balances fetch has succeeded for this
      # account yet. Writing 0 here would clobber a healthy balance (or the
      # opening balance the user typed during setup) and anchor a $0
      # valuation, so leave the account untouched instead.
      if balance.nil?
        Rails.logger.warn "RedbarkAccount::Processor - No balance available for redbark_account #{redbark_account.id}, skipping balance update"
        return
      end

      # Banking sign convention:
      # CreditCard and Loan balances are signed differently depending on the
      # upstream source (Fiskil/CDR — AU — reports the amount owed as a
      # negative balance; Plaid — US/CA — reports it as positive). The
      # provider-specific rule and the DebugLogEntry captured for an
      # unrecognised provider live on RedbarkAccount#normalized_liability_balance.
      if account.accountable_type == "CreditCard" || account.accountable_type == "Loan"
        balance = redbark_account.normalized_liability_balance(
          accountable_type: account.accountable_type,
          balance: balance,
          account: account
        )
      end

      Rails.logger.info "RedbarkAccount::Processor - Balance update: #{balance}"

      account.assign_attributes(
        balance: balance,
        cash_balance: balance,
        currency: redbark_account.currency || account.currency
      )
      account.save!

      balance
    end
end
