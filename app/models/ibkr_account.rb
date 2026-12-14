class IbkrAccount < ApplicationRecord
  include CurrencyNormalizable, Encryptable
  include IbkrAccount::DataHelpers

  if encryption_ready?
    encrypts :raw_holdings_payload
    encrypts :raw_activities_payload
    encrypts :raw_cash_report_payload
    encrypts :raw_equity_summary_payload
  end

  belongs_to :ibkr_item

  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :ibkr_account_id, uniqueness: { scope: :ibkr_item_id, allow_nil: true }

  def current_account
    account || linked_account
  end

  def ensure_account_provider!(account = nil)
    if account_provider.present?
      account_provider.update!(account: account) if account && account_provider.account_id != account.id
      return account_provider
    end

    acct = account || current_account
    return nil unless acct

    provider = AccountProvider
      .find_or_initialize_by(provider_type: "IbkrAccount", provider_id: id)
      .tap do |record|
        record.account = acct
        record.save!
      end

    reload_account_provider
    provider
  rescue => e
    Rails.logger.warn("IbkrAccount##{id}: failed to ensure AccountProvider link: #{e.class} - #{e.message}")
    nil
  end

  def upsert_from_ibkr_statement!(account_data)
    data = account_data.with_indifferent_access
    currency = parse_currency(data[:currency]) || "USD"
    equity_summary = merged_equity_summary(data[:equity_summary_in_base], currency)

    update!(
      ibkr_account_id: data[:ibkr_account_id],
      name: data[:name],
      currency: currency,
      current_balance: data[:current_balance],
      cash_balance: data[:cash_balance],
      institution_metadata: {
        provider_name: "Interactive Brokers",
        statement_from_date: data.dig(:statement, :from_date),
        statement_to_date: data.dig(:statement, :to_date)
      }.compact.merge(institution_metadata.to_h.slice("history"))
        .merge(equity_summary_metadata(equity_summary, currency))
        .merge("equity_summary_current" => applicable_equity_summary(data[:equity_summary_in_base], currency).any?)
        .compact,
      report_date: data[:report_date],
      raw_holdings_payload: data[:open_positions] || [],
      raw_activities_payload: {
        trades: data[:trades] || [],
        cash_transactions: data[:cash_transactions] || []
      },
      raw_cash_report_payload: data[:cash_report] || [],
      raw_equity_summary_payload: equity_summary,
      last_holdings_sync: Time.current,
      last_activities_sync: Time.current
    )
  end

  # Adds a statement's daily NAV rows (EquitySummaryByReportDateInBase) to
  # the stored ones, as #upsert_from_ibkr_statement! does for the current
  # statement. Used for the older windows the history walk fetches;
  # `statement_currency` is that statement's base currency.
  def merge_equity_summary!(rows, statement_currency: currency)
    return if Array(rows).empty?

    equity_summary = merged_equity_summary(rows, parse_currency(statement_currency) || currency)
    update!(
      raw_equity_summary_payload: equity_summary,
      institution_metadata: institution_metadata.to_h.merge(equity_summary_metadata(equity_summary, currency)).compact
    )
  end

  # The first day IBKR reports a non-zero NAV for in the base currency. Kept
  # in the metadata so charts can read it without decrypting the payload.
  def equity_summary_start_date
    institution_metadata.to_h["equity_summary_from"]&.to_date
  end

  # Whether the latest statement reported NAV in the base currency. When it
  # did not, its balance comes from positions and cash, and the stored NAV
  # is older than it. Accounts synced before this was recorded count as yes.
  def current_statement_reports_equity_summary?
    institution_metadata.to_h["equity_summary_current"] != false
  end

  def ibkr_provider
    ibkr_item.ibkr_provider
  end

  private

    # A Flex statement covers at most 365 days, so the daily NAV is kept
    # across statements rather than replaced by the latest one. A statement's
    # rows win on the days it reports (IBKR restates recent days), and stored
    # rows for every other day are kept. Rows without a date or a usable total
    # are dropped first, so they never replace a valid row for their day.
    #
    # Some Flex configurations omit the row currency; such a row is in the
    # base currency of the statement it came from, which is written onto it
    # so a later change of base currency does not reinterpret it.
    def merged_equity_summary(incoming_rows, incoming_currency)
      stored = Array(raw_equity_summary_payload).map { |row| with_currency(row, currency.presence || incoming_currency) }
      incoming = Array(incoming_rows).map { |row| with_currency(row, incoming_currency) }

      (stored + incoming)
        .filter_map do |row|
          next unless row.is_a?(Hash)

          data = row.with_indifferent_access
          date = parse_date(data[:report_date])
          [ [ date, data[:currency].presence&.upcase ], row ] if date && parse_decimal(data[:total])
        end
        .to_h
        .sort_by { |(date, _currency), _row| date }
        .map(&:last)
    end

    def with_currency(row, row_currency)
      return row unless row.is_a?(Hash) && row_currency.present?

      data = row.with_indifferent_access
      data[:currency].present? ? row : row.stringify_keys.merge("currency" => row_currency.to_s.upcase)
    end

    def equity_summary_metadata(rows, base_currency)
      first_row = applicable_equity_summary(rows, base_currency).find { |row| !parse_decimal(row.with_indifferent_access[:total]).zero? }

      { "equity_summary_from" => first_row && parse_date(first_row.with_indifferent_access[:report_date])&.iso8601 }
    end

    # The rows IbkrAccount::HistoricalBalancesSync applies: the base
    # currency's, or rows with no currency, never BASE_SUMMARY, with a date
    # and a total.
    def applicable_equity_summary(rows, base_currency)
      Array(rows).select do |row|
        next false unless row.is_a?(Hash)

        data = row.with_indifferent_access
        row_currency = data[:currency].presence&.upcase
        next false if row_currency == "BASE_SUMMARY"
        next false if row_currency.present? && row_currency != base_currency.to_s.upcase

        parse_date(data[:report_date]).present? && parse_decimal(data[:total]).present?
      end
    end
end
