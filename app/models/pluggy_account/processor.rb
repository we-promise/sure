# frozen_string_literal: true

class PluggyAccount::Processor
  include PluggyAccount::DataHelpers

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  # Dispatch a linked Pluggy account to the right child processor based on the
  # account type recorded in the snapshot: banking accounts → transactions,
  # investment accounts → holdings. Auth errors are re-raised so the
  # importer/syncer can mark the item for reconnect.
  def process
    return unless account.present?

    # A banking account imports its transactions, then anchors to the balance
    # Pluggy reports, as Plaid and Enable Banking do: a standing anchor the new
    # entries explain then moves forward instead of becoming a waypoint. An
    # investment account's value comes from its holdings, and the balance
    # Pluggy exposes on the (often synthesized) investment container is 0, so
    # holdings are imported first and the balance is derived from them.
    if investment?
      process_investments
    else
      # Captured before the import, which can cross midnight.
      date = Date.current
      # An account linked by hand can be in another currency, and rows are
      # booked in the account's.
      account.update!(currency: pluggy_account.currency) if pluggy_account.currency.present? && account.currency != pluggy_account.currency
      result = process_banking
      upsert_balance(date, transactions_ok: result[:transactions_ok])
      result.except(:transactions_ok)
    end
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

    def investment?
      type = (pluggy_account.raw_payload || {})["type"] || pluggy_account.account_type
      type.to_s.downcase == "investment"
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

      result = PluggyAccount::Transactions::Processor.new(pluggy_account).process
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

    # A movement that fails to import clears the container's window, so the
    # next sync reads its movements in full again; a snapshot read in full
    # and imported in full moves the window on to now. Today's total is anchored
    # only when every position imported and could be converted: until then
    # the last valuation stands.
    def process_investments
      date = Date.current
      failed_holdings = PluggyAccount::Investments::HoldingsProcessor.new(pluggy_account, date: date).process
      activities = PluggyAccount::Investments::ActivitiesProcessor.new(pluggy_account)
      counts = activities.process
      PluggyAccount::Investments::CashRouter.new(pluggy_account, activities.movements).route
      PluggyAccount::Investments::FixedIncomePricer.new(pluggy_account).price
      balance_error = upsert_investment_balance(date) if failed_holdings.to_i.zero?
      account.broadcast_sync_complete

      if counts[:failed].to_i > 0
        pluggy_account.update!(last_activities_sync: nil, activities_fetch_pending: false)
        capture_failure("Pluggy could not import #{counts[:failed]} investment movements for account #{pluggy_account.id}", failed: counts[:failed])
        return { error: I18n.t("pluggy_items.errors.transactions_incomplete", failed: counts[:failed], total: counts.values.sum) }
      end
      if pluggy_account.activities_fetch_pending?
        pluggy_account.update!(last_activities_sync: Time.current, activities_fetch_pending: false)
      end
      if failed_holdings.to_i > 0
        return { error: I18n.t("pluggy_items.errors.investments_incomplete", count: failed_holdings) }
      end
      return { error: balance_error } if balance_error

      { holdings: true }
    end

    # Investment accounts derive value from holdings, not the balance Pluggy reports
    # on the investment container: synthesized containers report 0, and even real
    # ones don't reliably expose a total that matches holdings. Holdings were just
    # imported above for `date`, so sum them and re-anchor — mirrors
    # Coinbase's holdings-value fallback. cash_balance is 0 (the value is invested,
    # none is brokerage cash); re-anchoring keeps the event-sourced ledger + the
    # reverse balance calc in sync so the holdings chart stops reading 0.
    # Returns an error message, without anchoring anything, when a position
    # cannot be converted to the balance's currency.
    def upsert_investment_balance(date)
      # Scope to THIS provider's holdings only (account_provider_id). An Account
      # can carry holdings from multiple providers (or manual entries) when a
      # Pluggy link is added to an account that already had holdings; summing all
      # of them would double-count the non-Pluggy value into the balance. Mirrors
      # HoldingsProcessor's own account_provider_id scoping.
      provider_id = pluggy_account.account_provider&.id
      holdings_scope = account.holdings.where(date: date)
      holdings_scope = holdings_scope.where(account_provider_id: provider_id) if provider_id
      # The container holds every investment, so positions in another
      # currency are converted, at the day's rate, to the currency the
      # balance is saved in.
      currency = pluggy_account.currency || account.currency
      balance = holdings_scope.to_a.sum(0.to_d) do |holding|
        Money.new(holding.amount, holding.currency).exchange_to(currency, date: date).amount
      end

      account.assign_attributes(
        balance: balance,
        cash_balance: 0,
        currency: currency
      )
      account.save!
      account.set_current_balance(balance, schedule_sync: false)
      nil
    rescue Money::ConversionError => e
      capture_failure("Pluggy investments for account #{pluggy_account.id} could not be converted to #{currency}", error: e.message)
      I18n.t("pluggy_items.errors.investments_unconvertible", currency: currency)
    end
end
