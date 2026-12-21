# frozen_string_literal: true

class PluggyAccount::Processor
  include PluggyAccount::DataHelpers

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  # Imports a linked Pluggy account's transactions, then anchors it to the
  # balance Pluggy reports, as Plaid and Enable Banking do: a standing anchor
  # the new entries explain then moves forward instead of becoming a waypoint.
  # Auth errors are re-raised so the importer/syncer can mark the item for
  # reconnect.
  def process
    return unless account.present?

    # Captured before the import, which can cross midnight.
    date = Date.current
    # An account linked by hand can be in another currency, and rows are
    # booked in the account's.
    account.update!(currency: pluggy_account.currency) if pluggy_account.currency.present? && account.currency != pluggy_account.currency
    result = process_banking
    upsert_balance(date, transactions_ok: result[:transactions_ok])
    PluggyAccount::CardDetailsProcessor.new(pluggy_account).process
    result.except(:transactions_ok)
  rescue Provider::Pluggy::AuthenticationError
    raise
  rescue => e
    Rails.logger.error "PluggyAccount::Processor - Failed for #{pluggy_account.id}: #{e.class} - #{e.message}"
    capture_failure("Pluggy could not process account #{pluggy_account.id}", error_class: e.class.name, error: e.message)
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
    #
    # That card balance is the limit in use, so it already counts the
    # installments of the coming bills, which Pluggy sends as rows dated in
    # those months and Sure books as scheduled entries. The anchor is the
    # balance at the end of today, so they come off it: the snapshot's rows,
    # plus the installments already booked ahead that the read says nothing
    # about (Transactions::Processor#scheduled_total). Without a snapshot
    # they are unknown, and the last anchor stands.
    def upsert_balance(date, transactions_ok:)
      balance = pluggy_account.current_balance || 0
      balance = -balance if account.accountable_type == "Loan"

      if credit_card?
        return if pluggy_account.raw_transactions_payload.nil?

        balance -= PluggyAccount::Transactions::Processor.new(pluggy_account).scheduled_total(today: date)
      end

      # A row that claimed an entry typed by hand left the blank entry it
      # had started in the account's loaded list, and saving the account
      # would validate it (Account::ProviderImportAdapter#import_transaction).
      account.entries.reset
      account.assign_attributes(
        balance: balance,
        cash_balance: balance,
        currency: pluggy_account.currency || account.currency
      )
      account.save!
      # Anchor the current-balance valuation so reverse sync reconciles
      # correctly. The item's syncer schedules the account sync once the
      # transactions are in, so this one does not.
      account.set_current_balance(balance, date: date, schedule_sync: false, reuse_explained_anchor: transactions_ok)
    end

    def credit_card?
      account.accountable_type == "CreditCard"
    end

    # Imports the snapshot the importer read. Only when every row of it is
    # imported are the entries Pluggy stopped reporting reconciled, and does
    # the account count as read up to now, so the next sync's window starts
    # from here. A snapshot the importer could not read is nil
    # and imports nothing.
    def process_banking
      snapshot = pluggy_account.raw_transactions_payload
      return { transactions: false, transactions_ok: false } if snapshot.nil?

      transactions = PluggyAccount::Transactions::Processor.new(pluggy_account)
      result = transactions.process
      account.broadcast_sync_complete

      unless result[:success]
        capture_failure(
          "Pluggy imported #{result[:imported]} of #{result[:total]} transactions for account #{pluggy_account.id}",
          failed: result[:failed], errors: result[:errors].first(10)
        )
        return { error: I18n.t("pluggy_items.errors.transactions_incomplete", failed: result[:failed], total: result[:total]), transactions_ok: false }
      end

      if result[:skipped].to_i.positive?
        capture_failure(
          "Pluggy sent #{result[:skipped]} transactions without an id, an amount or a date for account #{pluggy_account.id}; skipped",
          skipped: result[:skipped], transaction_ids: result[:skipped_ids].first(10)
        )
      end

      if result[:sign_mismatch_ids].present?
        capture_failure(
          "Pluggy sent #{result[:sign_mismatch_ids].size} transactions whose amount sign disagrees with their type for account #{pluggy_account.id}; booked by the sign",
          transaction_ids: result[:sign_mismatch_ids].first(10)
        )
      end

      # Nothing is changed for it: the rows are Pluggy's, and a bill's rows
      # can be dated a few days before its closing, so no date cut would
      # match the bill either. The log tells support where to look.
      if (mismatches = transactions.bill_total_mismatches).any?
        capture_failure(
          "Pluggy's rows for #{mismatches.size} closed card bills do not add up to the bill's total for account #{pluggy_account.id}",
          bills: mismatches.first(10)
        )
      end

      PluggyAccount::Transactions::Reconciler.new(pluggy_account).reconcile
      exclude_stale_card_authorizations
      pluggy_account.update!(transactions_synced_at: Time.current)
      { transactions: snapshot.any?, transactions_ok: true }
    end

    # The transactions processor stops importing a card authorization still
    # pending past STALE_AUTHORIZATION_AGE, but one imported while it was
    # recent stays: Pluggy keeps reporting it, so the reconciler keeps it
    # too. It is excluded the way SimpleFIN and Enable Banking exclude theirs,
    # marked, so Pluggy booking it later under the same id brings it back.
    def exclude_stale_card_authorizations
      return unless credit_card?

      days = PluggyAccount::Transactions::Processor::STALE_AUTHORIZATION_AGE.in_days.to_i
      Entry.auto_exclude_stale_pending(account: account, days: days, mark: true)
    end

    def capture_failure(message, **metadata)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: message,
        source: self.class.name,
        provider_key: "pluggy",
        family: pluggy_account.pluggy_item.family,
        account_provider: pluggy_account.account_provider,
        metadata: { pluggy_account_id: pluggy_account.id, **metadata }
      )
    end
end
