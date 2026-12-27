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
    equity_summary = merged_equity_summary(data[:equity_summary_in_base], currency, prefer_incoming: true)
    # As the parser picks the balance: NAV dated after the report date is not it.
    balance_from_nav = nav_totals_by_date(data[:equity_summary_in_base], currency).keys.any? { |date| date <= data[:report_date] }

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
        .merge("equity_summary_current" => balance_from_nav)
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

  # Adds the daily NAV rows (EquitySummaryByReportDateInBase) of an older
  # statement, as the history walk fetches them, to the stored ones. Stored
  # rows come from newer statements, so they win on a day both report. Assigns
  # only: the importer saves them together with the walk's progress.
  # `statement_currency` is that statement's base currency.
  def merge_older_equity_summary(rows, statement_currency: currency)
    return if Array(rows).empty?

    equity_summary = merged_equity_summary(rows, parse_currency(statement_currency) || currency, prefer_incoming: false)
    self.raw_equity_summary_payload = equity_summary
    self.institution_metadata = institution_metadata.to_h.merge(equity_summary_metadata(equity_summary, currency)).compact
  end

  # The first day IBKR reports a non-zero NAV for in the base currency. Kept
  # in the metadata so charts can read it without decrypting the payload.
  def equity_summary_start_date
    institution_metadata.to_h["equity_summary_from"]&.to_date
  end

  # Whether the latest statement reported NAV in the base currency for its
  # report date or before. When it did not, its balance comes from positions
  # and cash, and the stored NAV up to that date is older than it. Accounts
  # synced before this was recorded count as yes.
  def current_statement_reports_equity_summary?
    institution_metadata.to_h["equity_summary_current"] != false
  end

  def ibkr_provider
    ibkr_item.ibkr_provider
  end

  private

    # A Flex statement covers at most 365 days, so the daily NAV is kept
    # across statements rather than replaced by the latest one. IBKR restates
    # recent days, so on a day both report, the newer statement's row wins.
    # Rows without a date or a usable total never replace a valid one.
    #
    # Only what the NAV history reads is stored: IBKR's rows carry dozens of
    # other attributes, and the series grows by a row per trading day. Some
    # Flex configurations omit the row currency; such a row is in the base
    # currency of the statement it came from, which is written onto it so a
    # later change of base currency does not reinterpret it.
    def merged_equity_summary(incoming_rows, incoming_currency, prefer_incoming:)
      stored = equity_summary_totals(raw_equity_summary_payload, currency.presence || incoming_currency)
      incoming = equity_summary_totals(incoming_rows, incoming_currency)
      merged = prefer_incoming ? stored.merge(incoming) : incoming.merge(stored)

      merged.sort_by(&:first).map do |(date, row_currency), total|
        { "report_date" => date.iso8601, "currency" => row_currency, "total" => total.to_s("F") }
      end
    end

    def equity_summary_metadata(rows, base_currency)
      first_date, = nav_totals_by_date(rows, base_currency).find { |_date, total| !total.zero? }

      { "equity_summary_from" => first_date&.iso8601 }
    end
end
