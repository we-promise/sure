# frozen_string_literal: true

class OpenBankingIoAccount::Transactions::Processor
  include CurrencyNormalizable

  SOURCE = "open_banking_io"
  # Names some banks send in place of the shop's, such as "CARD-1234".
  PLACEHOLDER_NAME = /\A(card|pos|atm|kort)[\s\-_]/i
  MERCHANT_NAME_LIMIT = 100

  def initialize(open_banking_io_account)
    @open_banking_io_account = open_banking_io_account
  end

  # Returns whether every transaction was imported. Oldest first: the next fetch
  # starts from the newest imported one, so a run that is cut short leaves no gap.
  def process
    failures = rows.filter_map do |row|
      import(row)
      nil
    rescue => e
      { transaction_id: row["id"], error_class: e.class.name }
    end
    return true if failures.empty?

    open_banking_io_account.open_banking_io_item.capture_error(
      "Failed to import some transactions",
      StandardError.new("#{failures.size} transactions failed"),
      open_banking_io_account: open_banking_io_account,
      failures: failures.first(20)
    )
    false
  end

  private

    attr_reader :open_banking_io_account

    def rows
      @rows ||= open_banking_io_account.raw_transactions_payload.to_a.sort_by { |row| row["date"].to_s }
    end

    def import(row)
      # The amount has no sign of its own, and Sure stores money out as positive.
      debit = { "DBIT" => true, "CRDT" => false }.fetch(row["credit_debit_indicator"])
      amount = BigDecimal(row["amount"]).abs
      counterparty = row[debit ? "creditor_name" : "debtor_name"].to_s.squish
      remittance = row["remittance_information"].to_s.squish
      name = counterparty.presence || remittance.presence || I18n.t("transactions.unknown_name")

      currency = parse_currency(row["currency"]) || open_banking_io_account.current_account.currency
      date = Date.iso8601(row["date"])
      signed_amount = debit ? amount : 0 - amount # -amount makes a zero negative, which matches no stored amount
      adopt_earlier_copy(row["id"], date: date, amount: signed_amount, currency: currency)

      import_adapter.import_transaction(
        external_id: row["id"],
        source: SOURCE,
        amount: signed_amount,
        currency: currency,
        date: date,
        name: name,
        notes: [ remittance, row["note"].to_s.strip ].compact_blank.without(name).join("\n").presence,
        merchant: (merchant_named(counterparty) if debit)
      )
    end

    # An entry whose id is no longer in use takes over the new id, so the row is not imported twice.
    def adopt_earlier_copy(id, date:, amount:, currency:)
      return if imported_ids.include?(id)

      # Rows come oldest first, so the first date asked for covers the rest.
      @earlier_copies ||= unmatched_entries(date).group_by { |entry| [ entry.date, entry.amount, entry.currency ] }
      @earlier_copies[[ date, amount, currency ]]&.shift&.update!(external_id: id, source: SOURCE)
    end

    def imported_ids
      @imported_ids ||= entries.where(source: SOURCE, external_id: rows.pluck("id")).pluck(:external_id).to_set
    end

    def unmatched_entries(from)
      return [] if open_banking_io_account.current_account.account_providers.many?

      entries
        .where(entryable_type: "Transaction", parent_entry_id: nil, date: from..)
        .where.not(external_id: nil)
        .where.not(external_id: rows.pluck("id"))
        .order(:created_at)
    end

    def entries
      open_banking_io_account.current_account.entries
    end

    # Only for money out: on money in the counterparty is a payer, often a person.
    def merchant_named(name)
      name = name.first(MERCHANT_NAME_LIMIT)
      return if name.blank? || name.match?(PLACEHOLDER_NAME)

      import_adapter.find_or_create_merchant(
        provider_merchant_id: "open_banking_io_merchant_#{Digest::MD5.hexdigest(name.downcase)}",
        name: name,
        source: SOURCE
      )
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(open_banking_io_account.current_account)
    end

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for open-banking.io account #{open_banking_io_account.id}, using the account's currency")
    end
end
