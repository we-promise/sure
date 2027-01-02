class PlaidAccount::Processor
  include PlaidAccount::TypeMappable

  BalanceError = Class.new(StandardError)
  LinkChanged = Class.new(StandardError)
  ActivityLedger = Struct.new(:account)
  Result = Data.define(:transactions_applied, :investments_applied, :holdings_processed, :snapshot_rejected, :ledger)

  attr_reader :plaid_account, :as_of

  # `as_of` is the sync's date. Only the loan liability processors read it, to
  # date a variable rate change.
  def initialize(plaid_account, as_of: Date.current)
    @plaid_account = plaid_account
    @as_of = as_of
  end

  # Each step represents a different Plaid API endpoint / "product"
  #
  # Processing the account is the first step and if it fails, we halt the entire processor
  # Each subsequent step can fail independently, but we continue processing the rest of the steps
  def process(schedule_sync: true, &on_activity)
    if plaid_account.plaid_type == "investment"
      snapshot = PlaidAccount::Investments::HoldingsSnapshot.new(plaid_account, security_resolver: security_resolver)
      if snapshot.split_positions? || snapshot.single_cash_row? || plaid_account.provisional_ledger? ||
          plaid_account.current_account&.unanchored_plaid_activity?
        return process_split_holdings(snapshot, schedule_sync: schedule_sync, &on_activity)
      end
    end

    account, balance_info = process_account!
    transactions_ok = process_transactions
    investments_ok, holdings_processed = process_investments
    on_activity&.call(account)
    process_liabilities

    anchor_account!(
      account,
      balance_info,
      reuse_explained_anchor: transactions_ok && investments_ok,
      complete_positions: snapshot && investments_ok && holdings_processed.positive? && holdings_processed == snapshot.position_count
    )
    account.schedule_plaid_rebuild if schedule_sync && !account.defer_plaid_materialization?
    Result.new(transactions_ok, investments_ok, holdings_processed, false, account)
  end

  private
    def process_split_holdings(snapshot, schedule_sync:)
      # Investments activity comes from a rolling window, not the Transactions
      # cursor. Apply both feeds before any snapshot failure can strand them.
      account = plaid_account.current_account
      if !account && (transactions_processor.needs_ledger? || investment_transactions_processor.needs_ledger?)
        # A ledger needs a starting balance, but only a verified snapshot may
        # supply the provider's figures or create a balance anchor.
        account, = process_account!(balance: 0, cash_balance: 0, provisional: true)
      end

      if account
        activity = ActivityLedger.new
        # Resolve securities first, then keep both feeds on one destination
        # from the first write through the final Investments savepoint.
        transactions_ok = nil
        if plaid_account.raw_holdings_payload["transactions"].present? && (transactions_processor.needs_ledger? || transactions_processor.removals?)
          investments_ok, = process_investments(ledger: activity) { transactions_ok = process_transactions }
          transactions_ok = apply_split_transactions(activity) if transactions_ok.nil?
        else
          transactions_ok = apply_split_transactions(activity)
          investments_ok, = process_investments(ledger: activity)
        end
        account = activity.account || account
        yield activity.account if block_given? && activity.account
      else
        transactions_ok = investments_ok = true
      end

      # A link can appear during security resolution. Removals alone would
      # not have justified creating an unanchored ledger before publication.
      late_removals = !activity && transactions_processor.removals?
      account, published = publish_snapshot(snapshot, ledger: account) do
        transactions_ok = process_transactions if late_removals
      end
      if late_removals && account && !published
        transactions_ok = false
        transactions_ok = apply_split_transactions(ActivityLedger.new(account))
      end
      account.schedule_plaid_rebuild if schedule_sync && account && !account.defer_plaid_materialization?
      Result.new(transactions_ok, investments_ok, published ? snapshot.positions.size : 0, !published, account)
    rescue LinkChanged => error
      # The Item cursor is already saved. Other accounts still need their deltas.
      original_id = (activity&.account || account)&.id
      retry_ledger = handle_link_change(error, original_id, schedule: activity&.account.present?)
      Result.new(transactions_ok || false, investments_ok || false, 0, true, retry_ledger)
    end

    def handle_link_change(error, original_id, schedule:)
      original = link = nil
      PlaidAccount.transaction do
        link = AccountProvider.lock.find_by(provider: plaid_account)
        original = family.accounts.lock.find_by(id: original_id)
        DebugLogEntry.capture(
          category: "provider_sync", level: "warn", source: self.class.name, provider_key: "plaid",
          message: error.message, family: family, account: original, account_provider: link,
          metadata: { plaid_account_id: plaid_account.id, original_account_id: original_id }
        )
        original.schedule_plaid_rebuild if schedule && original && !original.defer_plaid_materialization?
      end
      nil
    rescue => scheduling_error
      DebugLogEntry.capture(
        category: "provider_sync", level: "error", source: self.class.name, provider_key: "plaid",
        message: "Failed to schedule a balance rebuild after a Plaid link change",
        family: family, account: original, account_provider: link,
        metadata: { plaid_account_id: plaid_account.id, original_account_id: original_id, error_class: scheduling_error.class.name }
      )
      # Let the Item retry the detached destination after siblings are processed.
      original if schedule
    end

    def apply_split_transactions(activity)
      return true unless transactions_processor.needs_ledger? || transactions_processor.removals?

      # The cursor already covers the whole delta. Keep unlink from cutting it in two.
      plaid_account.with_activity_ledger(activity) { process_transactions }
    end

    def publish_snapshot(snapshot, ledger:)
      # Resolve securities before locking the account. Always date the anchor
      # to the verified positions, even if the ledger explains the change.
      cash = snapshot.cash_balance
      PlaidAccount.uncached do
        PlaidAccount.transaction(requires_new: true) do
          account, balance_info = process_account!(cash_balance: cash, ledger: ledger, publishing: true)
          anchor_account!(account, balance_info, reuse_explained_anchor: false, split_snapshot: snapshot)
          yield
          [ account, true ]
        end
      end
    rescue PlaidAccount::Investments::HoldingsSnapshot::Unreconciled, ActiveRecord::RangeError,
           ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => error
      account = plaid_account.reload.current_account
      raise LinkChanged, "Plaid ledger changed during import" if ledger && account != ledger
      reason = error.is_a?(PlaidAccount::Investments::HoldingsSnapshot::Unreconciled) ? error.message : error.class.name
      DebugLogEntry.capture(
        category: "provider_sync", level: "warn", source: self.class.name, provider_key: "plaid",
        message: "Could not reconcile a Plaid split holdings snapshot; retained existing holdings and balance",
        family: family, account: account, account_provider: plaid_account.account_provider,
        metadata: { reason: reason }
      )
      [ account, false ]
    end

    def family
      plaid_account.plaid_item.family
    end

    # Shared securities reader and resolver
    def security_resolver
      @security_resolver ||= PlaidAccount::Investments::SecurityResolver.new(plaid_account)
    end

    def process_account!(balance: balance_calculator.balance, cash_balance: balance_calculator.cash_balance, ledger: nil, publishing: false, provisional: false)
      # Read from Plaid's data alone, before the account row is locked: an
      # investment's cash balance can wait on security lookups.
      balance_date = self.balance_date

      PlaidAccount.transaction do
        # Find existing account through account_provider or legacy plaid_account_id
        links = publishing ? AccountProvider.lock : AccountProvider
        account_provider = links.find_by(provider: plaid_account)
        account = if account_provider
          account_provider.account
        else
          # Legacy fallback: find by plaid_account_id if it still exists
          family.accounts.find_by(plaid_account_id: plaid_account.id)
        end

        # Reloaded under a row lock, so a user edit that commits while this
        # sync runs is seen with its field locks before the enrichment below.
        account&.lock!
        if ledger
          # Never publish to a different account after a relink.
          unless account == ledger && (account_provider || account.plaid_account_id == plaid_account.id)
            raise LinkChanged, "Plaid ledger changed during import"
          end
        end

        # Initialize new account if not found
        if account.nil?
          # Accounts are created here, inside the sync job, where Current.user
          # is nil -- so Account#assign_default_owner would fall back to the
          # family's first admin and silently hand a member's own connection to
          # someone else. Seed the owner from the item that produced it, before
          # the enrich_attributes calls below run validations.
          account = family.accounts.new(owner: plaid_account.plaid_item&.owner)
          account.accountable = map_accountable(plaid_account.plaid_type)
        end

        # Create or assign the accountable if needed
        if account.accountable.nil?
          accountable = map_accountable(plaid_account.plaid_type)
          account.accountable = accountable
        end

        # Name and subtype are the attributes a user can override for Plaid accounts
        # Use enrichable pattern to respect locked attributes
        account.enrich_attributes(
          {
            name: plaid_account.name
          },
          source: "plaid"
        )

        # Enrich subtype on the accountable, respecting locks
        account.accountable.enrich_attributes(
          {
            subtype: map_subtype(plaid_account.plaid_type, plaid_account.plaid_subtype)
          },
          source: "plaid"
        )

        new_account = account.new_record?
        if new_account
          account.assign_attributes(
            currency: plaid_account.currency,
            balance: balance,
            cash_balance: cash_balance
          )
        end
        account.save!

        account.auto_share_with_family! if new_account && account.family.share_all_by_default?

        # Create account provider link if it doesn't exist
        unless account_provider
          AccountProvider.find_or_create_by!(
            account: account,
            provider: plaid_account,
            provider_type: "PlaidAccount"
          )
        end
        if publishing || !account_provider
          plaid_account.reset_account_provider
          plaid_account.reset_linked_account
        end

        plaid_account.mark_provisional_ledger!(account) if provisional && new_account
        [ account, { balance: balance, cash_balance: cash_balance, balance_date: balance_date } ]
      end
    end

    def anchor_account!(account, balance_info, reuse_explained_anchor:, split_snapshot: nil, complete_positions: false)
      balance = balance_info[:balance]
      cash_balance = balance_info[:cash_balance]
      balance_date = balance_info[:balance_date]

      account.with_lock do
        manager = Account::CurrentBalanceManager.new(account)
        behind_anchor = manager.has_current_anchor? && manager.current_date > balance_date
        if split_snapshot
          if account.awaiting_plaid_investment_anchor? && account.valuations.reconciliation.joins(:entry).exists?(entries: { date: balance_date })
            raise PlaidAccount::Investments::HoldingsSnapshot::Unreconciled, "existing_reconciliation"
          end
          newer_holding = account.holdings.where(account_provider: plaid_account.account_provider).where("date > ?", balance_date).exists?
          if behind_anchor || newer_holding
            raise PlaidAccount::Investments::HoldingsSnapshot::Unreconciled, "stale_snapshot"
          end

          if split_snapshot.positions.empty?
            # Cash alone has no dated position to displace an older snapshot.
            if account.current_holdings.exists?
              raise PlaidAccount::Investments::HoldingsSnapshot::Unreconciled, "no_security_positions"
            end
          else
            holdings_processor.import_reconciled_snapshot(split_snapshot, date: balance_date)
          end
        end

        if !behind_anchor && account.currency != plaid_account.currency
          account.update!(currency: plaid_account.currency)
        end

        result = manager.set_current_balance(
          balance,
          date: balance_date,
          reuse_explained_anchor: reuse_explained_anchor
        )
        raise BalanceError, "Failed to set current balance: #{result.error}" unless result.success?

        if split_snapshot || (complete_positions && !result.historical? && plaid_account.account_provider&.account_id == account.id)
          plaid_account.record_verified_snapshot!(account, balance_date, cash_only: split_snapshot && split_snapshot.positions.empty?)
        end
        account.update!(cash_balance: cash_balance) unless result.historical?
      end
    rescue BalanceError => e
      report_exception(e)
      raise
    end

    def transactions_processor
      @transactions_processor ||= PlaidAccount::Transactions::Processor.new(plaid_account)
    end

    def investment_transactions_processor
      @investment_transactions_processor ||= PlaidAccount::Investments::TransactionsProcessor.new(plaid_account, security_resolver: security_resolver)
    end

    def process_transactions
      transactions_processor.process
      true
    rescue => e
      report_exception(e)
      false
    end

    def process_investments(**options, &before_writes)
      # Ordinary positions commit individually, so a later failure does not
      # undo the rows already written.
      written = Set.new
      complete = investment_transactions_processor.process(**options, &before_writes)
      holdings_processor.process { |id| written << id } unless options[:ledger]
      [ complete, written.size ]
    rescue LinkChanged
      raise
    rescue => e
      report_exception(e)
      [ false, written.size ]
    end

    def holdings_processor
      PlaidAccount::Investments::HoldingsProcessor.new(plaid_account, security_resolver: security_resolver, currency: plaid_account.currency)
    end

    def process_liabilities
      type = plaid_account.plaid_type
      subtype = plaid_account.plaid_subtype

      # The `credit` branch is deliberately subtype-agnostic, mirroring
      # AccountsSnapshot#can_fetch_liabilities?. Matching only "credit card"
      # here meant a credit/paypal account fetched and stored the raw
      # liabilities response but never updated minimum_payment or apr, leaving
      # the user-visible figures blank.
      if type == "credit"
        PlaidAccount::Liabilities::CreditProcessor.new(plaid_account).process
      elsif type == "loan" && subtype == "mortgage"
        PlaidAccount::Liabilities::MortgageProcessor.new(plaid_account, as_of: as_of).process
      elsif type == "loan" && subtype == "student"
        PlaidAccount::Liabilities::StudentLoanProcessor.new(plaid_account, as_of: as_of).process
      end
    rescue => e
      report_exception(e)
    end

    # Plaid dates each holding with the institution's price date, which for a
    # sync run before the close is the previous session's; the total it reports
    # alongside is as of that same date. Anchoring that total on today would
    # set it against holdings later repriced for today, and the difference
    # would read as cash on every day in between -- the shift #3815 removed
    # from IBKR. The anchor goes on the holdings snapshot's date, the date the
    # holdings processor writes every holding of this sync on.
    def balance_date
      return Date.current unless plaid_account.plaid_type == "investment"

      plaid_account.holdings_snapshot_date
    end

    def balance_calculator
      if plaid_account.plaid_type == "investment"
        @balance_calculator ||= PlaidAccount::Investments::BalanceCalculator.new(plaid_account, security_resolver: security_resolver)
      else
        balance = plaid_account.current_balance || plaid_account.available_balance || 0

        # We don't currently distinguish "cash" vs. "non-cash" balances for non-investment accounts.
        OpenStruct.new(
          balance: balance,
          cash_balance: balance
        )
      end
    end

    def report_exception(error)
      Sentry.capture_exception(error) do |scope|
        scope.set_tags(plaid_account_id: plaid_account.id)
      end
    end
end
