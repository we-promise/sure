# frozen_string_literal: true

class PluggyAccount::Transactions::Processor
  include PluggyAccount::DataHelpers

  # Between the merchant's name and the bank's description (#transaction_name).
  NAME_SEPARATOR = " - "

  # See #stale_authorization? and #installment_date.
  STALE_AUTHORIZATION_AGE = 30.days

  # Pluggy's categoryId has 8 digits, the first two its group
  # (GET /categories). Money moved between the holder's own accounts (04) or
  # into and out of investments (03) is neither spending nor income, except a
  # cash withdrawal (0401), which is spent with no account in Sure to follow
  # it, and interest and dividends (0306), which are income.
  FUNDS_MOVEMENT_CATEGORY = /\A(?:04(?!01)|03(?!06))\d{6}\z/

  # A card bill's payment ("Pagamento recebido"). Pluggy lists it under the
  # next bill's billId, so it is not part of the bill it pays.
  CARD_PAYMENT_CATEGORY = "05100000"

  attr_reader :pluggy_account

  def initialize(pluggy_account)
    @pluggy_account = pluggy_account
  end

  # Imports every row of the snapshot. A row Pluggy sends without an id, an
  # amount or a date can never be imported, so it is skipped and counted
  # apart from the failures: it would otherwise fail the account on every
  # sync. A row that raises is a failure, and is read again next sync.
  def process
    unless pluggy_account.raw_transactions_payload.present?
      return { success: true, total: 0, imported: 0, skipped: 0, failed: 0, errors: [] }
    end

    transactions = importable_rows

    imported_count = 0
    skipped_ids = []
    errors = []

    # Each row is imported in its own database transaction, so a large
    # snapshot does not hold one open.
    transactions.each_with_index do |transaction_data, index|
      transaction_id = transaction_data.try(:[], "id") || transaction_data.try(:[], :id) || "unknown"

      if process_transaction(transaction_data)
        imported_count += 1
      else
        skipped_ids << transaction_id
      end
    rescue => e
      Rails.logger.error "PluggyAccount::Transactions::Processor - Error processing transaction #{transaction_id}: #{e.class}: #{e.message}"
      errors << { index: index, transaction_id: transaction_id, error: "#{e.class}: #{e.message}" }
    end

    {
      success: errors.empty?,
      total: transactions.count,
      imported: imported_count,
      skipped: skipped_ids.count,
      skipped_ids: skipped_ids,
      failed: errors.count,
      errors: errors,
      sign_mismatch_ids: transactions.select { |row| row.is_a?(Hash) && sign_mismatch?(row.with_indifferent_access) }.map { |row| row["id"] || row[:id] }
    }
  end

  # What the snapshot's rows dated after `today` add to the account, in its
  # currency and signed as their entries: a card's upcoming installments.
  # Pluggy's card balance already counts them, while Sure leaves an entry
  # dated in the future out of the balance until its day (Entry#scheduled?),
  # so the anchor is Pluggy's figure less this. Pending rows are left out, as
  # Account#scheduled_entries_total_money leaves them out of the projection.
  # Installments booked ahead that the read says nothing about are added
  # from the ledger (#uncovered_scheduled_total).
  def scheduled_total(today: Date.current)
    importable_rows.sum(BigDecimal("0")) do |row|
      next 0 unless row.is_a?(Hash)

      data = row.with_indifferent_access
      booking = booking(data)
      next 0 if booking.nil? || pending?(data) || booking[:date] <= today || booking[:currency] != account.currency

      booking[:amount]
    end + uncovered_scheduled_total(today)
  end

  # The day Pluggy dates an entry's row on, recorded when it is booked: an
  # installment can be booked months after it (#installment_date), and what a
  # read covers is known in Pluggy's dates.
  def self.provider_date(entry)
    pluggy = entry.entryable.try(:extra).to_h["pluggy"]
    Date.iso8601(pluggy["date"]) if pluggy.is_a?(Hash) && pluggy["date"].present?
  rescue Date::Error
    nil
  end

  # The earliest day the snapshot has a row on; nil when it has none. A read
  # from a given day returns nothing dated before it.
  def self.snapshot_from(pluggy_account)
    helper = new(pluggy_account)
    Array(pluggy_account.raw_transactions_payload).filter_map { |row| helper.send(:parse_date, row["date"]) if row.is_a?(Hash) }.min
  end

  # The closed bills whose rows in the snapshot do not add up to the total
  # Pluggy reports for them (GET /bills), as { bill_id:, due_date:,
  # difference: } with the rows' sum less the total. Each row counts at the
  # amount it is booked with. Only bills the snapshot holds whole are
  # checked: a sync that read a window holds just part of the older ones.
  def bill_total_mismatches
    return [] unless credit_card?

    rows = Array(pluggy_account.raw_transactions_payload).select { |row| row.is_a?(Hash) }.map(&:with_indifferent_access)
    first_date = rows.filter_map { |row| parse_date(row[:date]) }.min
    return [] if first_date.nil?

    sums = rows.each_with_object(Hash.new(BigDecimal("0"))) do |row, totals|
      bill_id = row.dig(:creditCardMetadata, :billId).to_s
      next if bill_id.blank? || row[:categoryId].to_s == CARD_PAYMENT_CATEGORY

      amount = booking(row)&.dig(:amount)
      totals[bill_id] += amount if amount
    end

    pluggy_account.bills.covered_since(first_date).filter_map do |bill|
      total = parse_decimal(bill[:totalAmount])&.round(2)
      next if total.nil?

      difference = sums[bill[:id].to_s].round(2) - total
      { bill_id: bill[:id].to_s, due_date: bill[:dueDate].to_s[0, 10], difference: difference.to_s("F") } if difference.abs > BigDecimal("0.01")
    end
  end

  private

    def account
      @pluggy_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    # An installment moved past today that this read says nothing about is in
    # no later snapshot, and Pluggy's balance still counts it: one Pluggy
    # dates on or before the read's first day, the entries the reconciler
    # keeps for the same reason, and every one after a read with no rows.
    def uncovered_scheduled_total(today)
      window_from = self.class.snapshot_from(pluggy_account)
      reported_ids = Array(pluggy_account.raw_transactions_payload).filter_map { |row| row["id"].to_s if row.is_a?(Hash) }
      account.entries.where(source: "pluggy", entryable_type: "Transaction", currency: account.currency)
        .where("entries.date > ?", today).where.not(external_id: reported_ids).includes(:entryable)
        .sum(BigDecimal("0")) do |entry|
          provider_date = self.class.provider_date(entry)
          provider_date.present? && (window_from.nil? || provider_date <= window_from) ? entry.amount : 0
        end
    end

    def process_transaction(transaction_data)
      return nil unless account.present?

      data = transaction_data.with_indifferent_access

      # Extract transaction fields from the provider's API response
      external_id = (data[:id] || data[:transaction_id]).to_s
      return nil if external_id.blank?

      booking = booking(data)
      return nil if booking.nil?

      amount, currency, date, provider_date, fx = booking.values_at(:amount, :currency, :date, :provider_date, :fx)

      name = transaction_name(data)

      # Build provider-specific metadata for transaction.extra
      extra = build_extra_metadata(data)
      extra["pluggy"]["date"] = provider_date.iso8601
      extra["pluggy"].merge!("fx_from" => fx[:currency], "fx_amount" => fx[:amount].to_s) if fx

      # debug (not info): this fires per-transaction on every sync, so info-level
      # would flood the log, and amount is financial PII — keep the trace at debug
      # and log only the external_id + date identifiers, not the amount.
      Rails.logger.debug "PluggyAccount::Transactions::Processor - Importing transaction: id=#{external_id} date=#{date}"

      # Use ProviderImportAdapter for proper deduplication via external_id + source
      import_adapter.import_transaction(
        external_id: external_id,
        amount: amount,
        currency: currency,
        date: date,
        name: name[0..254], # Limit to 255 chars
        source: "pluggy",
        extra: extra,
        # A hint only: a confirmed transfer, an edited row and an account
        # type's own kind win over it (Account::ProviderImportAdapter).
        kind: kind_hint(data),
        # Pluggy keeps a transaction's id when it goes from pending to
        # posted, so a posted row never needs another row's pending entry:
        # matched by amount, it would take over a different purchase. An
        # entry typed by hand or scheduled ahead is still claimed.
        allow_pending_matching: false,
        name_extra_keys: { "pluggy" => [ "merchant" ] },
        # The snapshot is all of Pluggy's metadata, so a field it no longer
        # sends (say, fx_from) is dropped instead of kept from an older sync.
        replace_extra_namespaces: [ "pluggy" ]
      )
    end

    # The merchant's name joined to the bank's description when Pluggy sends
    # both and they differ, as SimplefinEntry::Processor#name does: the
    # merchant alone gives distinct transactions one name. Pluggy sends some
    # rows with an empty description.
    def transaction_name(data)
      description = data[:description].presence
      merchant = merchant_name(data).presence
      return "#{merchant}#{NAME_SEPARATOR}#{description}" if merchant && description && !merchant.to_s.strip.casecmp?(description.to_s.strip)

      description || merchant || I18n.t("pluggy_items.transaction_default_name")
    end

    # The rows this import books: pending ones only when they are imported at
    # all, and never a card authorization left pending (#stale_authorization?).
    def importable_rows
      rows = pluggy_account.raw_transactions_payload || []
      rows = rows.reject { |row| row.is_a?(Hash) && pending?(row.with_indifferent_access) } unless pending_enabled?
      rows.reject { |row| row.is_a?(Hash) && stale_authorization?(row.with_indifferent_access) }
    end

    # The amount, currency and date a row is booked with; nil for a row
    # without an amount or a date. A purchase in another currency carries the
    # operation's amount and currency plus `amountInAccountCurrency`, the
    # figure the account (e.g. a BRL card bill) is actually charged. It is
    # booked at that one in the account's currency, and the operation's is
    # kept in extra (fx), as Monobank does.
    def booking(data)
      fx = foreign_operation(data)
      amount = parse_transaction_amount(fx ? data.merge(amount: fx[:account_amount]) : data)
      return if amount.nil?

      date = parse_date(data[:date] || data[:transaction_date] || data[:posted_at])
      return if date.nil?

      currency = fx ? account.currency : extract_currency(data, fallback: account.currency)
      fx = fx.merge(amount: round_money(fx[:amount], fx[:currency])) if fx
      { amount: round_money(amount, currency), currency:, date: installment_date(data, date), provider_date: date, fx: }
    end

    def parse_transaction_amount(data)
      data = data.with_indifferent_access
      amount = parse_decimal(data[:amount])
      return nil if amount.nil?

      # Sure: positive = money out. Pluggy signs bank transactions from the
      # account holder's side (positive = money in), so those are negated, but
      # signs credit card transactions from the card ledger's side (positive =
      # a new charge, negative = a payment or refund), which already matches
      # Sure. See https://docs.pluggy.ai/docs/transactions.
      credit_card? ? amount : -amount
    end

    # Whether the amount's sign disagrees with Pluggy's DEBIT/CREDIT `type`:
    # money in is CREDIT on a bank account and a negative amount on a card.
    # The sign is what the entry is booked with (TrueLayer keeps its type as
    # metadata too); a disagreement is only reported, to learn whether some
    # bank signs its rows the other way.
    def sign_mismatch?(data)
      type = data[:type].to_s.upcase
      amount = parse_decimal(data[:amount])
      return false unless type.in?(%w[DEBIT CREDIT]) && amount.present? && !amount.zero?

      money_in = credit_card? ? amount.negative? : amount.positive?
      money_in != (type == "CREDIT")
    end

    # Whether pending transactions are imported: PLUGGY_INCLUDE_PENDING when
    # set, else the instance's "include pending transactions" setting, as for
    # SimpleFIN.
    def pending_enabled?
      if ENV["PLUGGY_INCLUDE_PENDING"].present?
        Rails.configuration.x.pluggy.include_pending
      else
        Setting.syncs_include_pending
      end
    end

    # Pluggy keeps a card's open-bill purchases and future installments
    # PENDING until the bill closes, yet each already carries the bill it posts
    # to (creditCardMetadata.billPostDate) and keeps its id when it posts. They
    # are real spending, so only a card transaction with no bill yet (a bare
    # authorization) stays pending; otherwise budgets would miss the open bill.
    def pending?(data)
      return false unless data[:status].to_s.upcase == "PENDING"
      return true unless credit_card?

      data.dig(:creditCardMetadata, :billPostDate).blank?
    end

    # A card authorization clears within days. One still PENDING, with no
    # bill, long after its date is a leftover Pluggy never cleared: banks
    # (XP, for one) leave the whole amount of an installment purchase pending
    # next to the installments that posted, which would count it twice.
    def stale_authorization?(data)
      return false unless credit_card? && pending?(data)

      date = parse_date(data[:date])
      date.present? && date < STALE_AUTHORIZATION_AGE.ago.to_date
    end

    # Installment n of a purchase belongs to the bill n - 1 months after it.
    # Recent installments carry a date inside that bill, but older ones (Open
    # Finance data from before mid-2025) can come dated on or near the
    # purchase, which piles the purchase into one month. Such an installment
    # is moved n - 1 months on when its date falls outside its own bill
    # (#bill_periods). One dated inside it keeps the bank's date: installments
    # paid ahead (Nubank's "antecipação") and installment 2 of a purchase late
    # in the month are already where they were charged. With no bill, or a
    # bill whose dates are unknown, nothing tells where it belongs, so the
    # date is kept too.
    def installment_date(data, date)
      return date unless credit_card?

      meta = data.with_indifferent_access[:creditCardMetadata]
      return date unless meta.is_a?(Hash)

      meta = meta.with_indifferent_access
      number = meta[:installmentNumber].to_i
      return date if number < 2 || meta[:billPostDate].present? || meta[:billId].blank?

      period = bill_periods[meta[:billId].to_s]
      return date if period.nil? || period.cover?(date)

      purchase = parse_date(meta[:purchaseDate])
      purchase.nil? ? date : purchase.next_month(number - 1)
    end

    # The span of dates of each bill (billId): from its rows in the snapshot
    # that are not installment 2 or later, the ones whose date can be off,
    # joined with the span its closing dates give (PluggyAccount::Bills#periods).
    # The bills cover a sync that read only part of the history, and a bill
    # whose rows are all installments.
    def bill_periods
      @bill_periods ||= pluggy_account.bills.periods.merge(bill_periods_from_rows) do |_id, from_bills, from_rows|
        [ from_bills.begin, from_rows.begin ].min..[ from_bills.end, from_rows.end ].max
      end
    end

    def bill_periods_from_rows
      Array(pluggy_account.raw_transactions_payload).each_with_object({}) do |row, periods|
        next unless row.is_a?(Hash)

        row = row.with_indifferent_access
        meta = row[:creditCardMetadata]
        next unless meta.is_a?(Hash)

        meta = meta.with_indifferent_access
        date = parse_date(row[:date])
        next if meta[:billId].blank? || meta[:installmentNumber].to_i >= 2 || date.nil?

        period = periods[meta[:billId].to_s]
        periods[meta[:billId].to_s] = period ? ([ period.begin, date ].min..[ period.end, date ].max) : (date..date)
      end
    end

    def credit_card?
      pluggy_account.account_type.to_s.downcase.include?("credit")
    end

    def build_extra_metadata(data)
      data = data.with_indifferent_access
      {
        "pluggy" => {
          "id" => data[:id]&.to_s,
          "pending" => pending?(data),
          "merchant" => merchant_name(data),
          "category" => data[:category],
          "category_id" => data[:categoryId]&.to_s
        }.compact
      }
    end

    def kind_hint(data)
      "funds_movement" if data[:categoryId].to_s.match?(FUNDS_MOVEMENT_CATEGORY)
    end

    def merchant_name(data)
      merchant = data[:merchant]
      merchant.is_a?(Hash) ? merchant[:name] : merchant
    end

    # The operation's currency and amount when it differs from the account's
    # and Pluggy reports what the account was charged; nil otherwise, in which
    # case the entry keeps the operation's own amount and currency.
    def foreign_operation(data)
      operation_currency = extract_currency(data)
      return if operation_currency.blank? || account.currency.blank? || operation_currency == account.currency.to_s.upcase

      account_amount = parse_decimal(data[:amountInAccountCurrency])
      return if account_amount.nil?

      { currency: operation_currency, amount: parse_decimal(data[:amount]), account_amount: account_amount }
    end

    # Override DataHelpers#extract_currency to honor Pluggy's `currencyCode`
    # (Pluggy returns `currencyCode`, not `currency`).
    def extract_currency(data, fallback: nil)
      data = data.with_indifferent_access
      code = data[:currencyCode] || data[:currency]
      code = code[:code] if code.is_a?(Hash)
      return fallback if code.blank?
      code.to_s.upcase
    end
end
