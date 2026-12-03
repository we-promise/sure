class AkahuAccount::Processor
  include CurrencyNormalizable

  SanitizedProcessingError = Class.new(StandardError)

  attr_reader :akahu_account

  def initialize(akahu_account)
    @akahu_account = akahu_account
  end

  def process
    unless akahu_account.current_account.present?
      Rails.logger.info "AkahuAccount::Processor - No linked account for akahu_account #{akahu_account.id}, skipping processing"
      return
    end

    # Capture the reading's date before the import can cross midnight.
    date = Date.current

    anchor_balance = process_account!
    process_holdings
    transactions_result = process_transactions

    # Anchored after the import, never before: Account::CurrentBalanceManager
    # judges the standing anchor against the ledger, so this sync's entries
    # must already be persisted. A partial import is not trusted for that.
    anchor_current_balance!(
      anchor_balance,
      date,
      reuse_explained_anchor: transactions_result[:success] == true
    )

    transactions_result
  rescue StandardError => e
    Rails.logger.error "AkahuAccount::Processor - Failed to process account akahu_account_id=#{akahu_account.id} error_class=#{e.class.name}"
    report_exception(e, "account")
    raise
  end

  private

    def process_account!
      account = akahu_account.current_account
      balance = akahu_account.current_balance || 0

      balance = balance.abs if account.accountable_type.in?(%w[CreditCard Loan])
      cash_balance = account.accountable_type == "Investment" ? 0 : balance
      currency = parse_currency(akahu_account.currency) || account.currency || "NZD"

      account.update!(cash_balance: cash_balance, currency: currency)

      balance
    end

    # The reading becomes a current_anchor valuation, and a stale anchor is kept
    # as a reconciliation waypoint when the ledger does not explain the move.
    # Investment accounts that report no transactions (e.g. Kernel) get a real
    # balance curve from those waypoints instead of a flat line bridged by a
    # single cash adjustment. AkahuItem::Syncer schedules the account syncs.
    def anchor_current_balance!(balance, date, reuse_explained_anchor:)
      result = akahu_account.current_account.set_current_balance(
        balance,
        date: date,
        schedule_sync: false,
        reuse_explained_anchor: reuse_explained_anchor
      )
      raise StandardError, "Failed to set current balance: #{result.error}" unless result.success?
    end

    def process_transactions
      AkahuAccount::Transactions::Processor.new(akahu_account).process
    rescue => e
      report_exception(e, "transactions")
      Rails.logger.error "AkahuAccount::Processor - Failed to process transactions akahu_account_id=#{akahu_account.id} error_class=#{e.class.name}"
      { success: false, failed: 1, errors: [ { error: I18n.t("akahu_item.errors.account_processing_failed") } ] }
    end

    # Holdings are best-effort: a malformed portfolio entry must not fail the
    # account sync, which would also drop the balance update and transactions.
    def process_holdings
      AkahuAccount::HoldingsProcessor.new(akahu_account).process
    rescue => e
      report_exception(e, "holdings")
      Rails.logger.error "AkahuAccount::Processor - Failed to process holdings akahu_account_id=#{akahu_account.id} error_class=#{e.class.name}"
      nil
    end

    def report_exception(error, context)
      safe_error = SanitizedProcessingError.new("Akahu account processing failed")

      Sentry.capture_exception(safe_error) do |scope|
        scope.set_tags(
          akahu_account_id: akahu_account.id,
          context: context,
          error_class: error.class.name
        )
        scope.set_context(
          "akahu_account_processor",
          {
            akahu_account_id: akahu_account.id,
            context: context,
            error_class: error.class.name
          }
        )
      end
    end

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Akahu account #{akahu_account.id}, falling back to account currency")
    end
end
