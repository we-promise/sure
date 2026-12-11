# frozen_string_literal: true

class PluggyAccount::Investments::HoldingsProcessor
  include PluggyAccount::DataHelpers
  include PluggyAccount::Investments::DataHelpers

  # `date` is the day the positions are booked on, the same one the caller
  # sums them on, so a sync running across midnight does not book them on
  # one day and read them on the next.
  def initialize(pluggy_account, date: Date.current)
    @pluggy_account = pluggy_account
    @date = date
  end

  # How many positions failed to import; each is logged for support. Pluggy
  # may list the same security more than once (two applications in one
  # fund): they are one position, booked with their units and amounts added
  # up. Once all positions import, one booked earlier the same day that
  # Pluggy no longer reports is removed, so it is not counted in today's
  # total. One Pluggy still reports but gives no value for keeps its last
  # value, carried to today when today has no row yet, and is logged:
  # counting it as a failure would hold the whole balance back for as long
  # as Pluggy sends it so.
  def process
    holdings = @pluggy_account.raw_holdings_payload
    return 0 if holdings.nil?

    booked_ids = []
    unvalued_security_ids = []
    positions = holdings.map(&:with_indifferent_access).group_by { |data| security_key(data) }
    failed = positions.count do |key, rows|
      next false if key.blank?

      outcome, record = process_position(key, rows)
      booked_ids << record.id if outcome == :booked && record.respond_to?(:id)
      if outcome == :unvalued
        unvalued_security_ids << record.id
        booked_ids << carry_last_value_forward(record)&.id
        rows.each { |data| log_unvalued(data) }
      end
      false
    rescue => e
      Rails.logger.error "PluggyAccount::Investments::HoldingsProcessor - #{e.class}: #{e.message}"
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Pluggy could not import investment #{rows.first['id']} on account #{@pluggy_account.id}",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, investment_ids: rows.map { |data| data["id"] }, error_class: e.class.name, error: e.message }
      )
      true
    end
    remove_positions_no_longer_held(booked_ids.compact, unvalued_security_ids) if failed.zero?
    failed
  end

  private

    def account
      @pluggy_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    # Today's rows only: earlier days are the position's history, and other
    # providers' holdings on the same account are not Pluggy's to remove.
    # Rows are kept by id, as the import adapter returned them, so a position
    # whose security the user remapped is kept under the security it now
    # has; an unvalued one is kept by the security Pluggy names, either way.
    def remove_positions_no_longer_held(booked_ids, unvalued_security_ids)
      provider_id = @pluggy_account.account_provider&.id
      return unless provider_id

      today = account.holdings.where(date: @date, account_provider_id: provider_id)
      kept = today.where(id: booked_ids)
        .or(today.where(security_id: unvalued_security_ids))
        .or(today.where(provider_security_id: unvalued_security_ids))
      today.where.not(id: kept.select(:id)).delete_all
    end

    def log_unvalued(holding_data)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Pluggy reported investment #{holding_data['id']} on account #{@pluggy_account.id} with no value; its last value is kept",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, investment_id: holding_data["id"] }
      )
    end

    # Pluggy uses `code`/`isin` for tickered securities. Fixed-income holdings
    # (CDB/LCI/LCA) carry neither, so they fall back to the per-holding `id`
    # as a unique Security key -- their shared `name`/`issuer` would otherwise
    # collide and collapse the distinct positions into one.
    def security_key(data)
      (data[:code].presence || data[:isin].presence || data[:id]).to_s.upcase.strip
    end

    # [:booked, the holding row] for a position imported, [:unvalued,
    # security] for one Pluggy gives no value for, nil for one it names no
    # security for. `rows` are the investments Pluggy lists for the security.
    def process_position(key, rows)
      data = rows.first
      security = resolve_security(key, data)
      return unless security

      terms = rows.map { |row| position_terms(row, security) }
      return [ :unvalued, security ] if terms.any? { |_, _, amount| amount.nil? }

      quantity, price, amount = terms.first
      if terms.many?
        quantity = terms.sum { |units, _, _| units }
        amount = terms.sum { |_, _, value| value }
        price = quantity.zero? ? 0 : amount / quantity
      end

      holding = import_adapter.import_holding(
        security: security,
        quantity: quantity,
        amount: amount,
        currency: (data[:currencyCode] || account.currency).to_s.upcase,
        date: @date,
        price: price,
        cost_basis: cost_basis(rows),
        account_provider_id: @pluggy_account.account_provider&.id,
        source: "pluggy",
        delete_future_holdings: false
      )
      [ :booked, holding ]
    end

    # Today's row for a position Pluggy gives no value for: the one already
    # there, else a copy of its last one, so today's total still counts it.
    # Nil when the position was never booked. A row the user remapped sits
    # under the security they chose, with Pluggy's in provider_security.
    def carry_last_value_forward(security)
      provider_id = @pluggy_account.account_provider&.id
      return unless provider_id

      rows = account.holdings.where(account_provider_id: provider_id)
      rows = rows.where(security_id: security.id).or(rows.where(provider_security_id: security.id))
      today = rows.find_by(date: @date)
      return today if today

      last = rows.where(date: ...@date).order(date: :desc).first
      return unless last

      last.dup.tap { |holding| holding.update!(date: @date, external_id: nil) }
    end

    # Units, unit price and value of a position. Pluggy never sends a `price`
    # field: the unit price is `value` (quantity * value == amount), with
    # `price` kept as a fallback for any other payload. Either of quantity and
    # value may be missing while the amount is there; the position is still
    # imported, the missing figure derived from the others. When both are
    # missing it keeps the units it was last booked with, so its unit price
    # stays comparable with the earlier ones FixedIncomePricer reads, and is
    # one unit at its amount when it has none. Nil when nothing gives its value.
    def position_terms(data, security)
      quantity = parse_decimal(data[:quantity])
      price = parse_decimal(data[:value]) || parse_decimal(data[:price])
      amount = parse_decimal(data[:amount])
      amount ||= quantity * price if quantity && price
      return [ nil, nil, nil ] if amount.nil?
      # A position redeemed in full reports zeros: booked as zero units, it
      # closes the position, so nothing is derived from it.
      return [ quantity || 0, price || 0, amount ] if amount.zero?

      quantity = nil if quantity&.zero?
      price = nil if price&.zero?
      if quantity.nil? && price.nil?
        quantity = units_last_booked(security) || 1
        price = amount / quantity
      elsif quantity.nil?
        quantity = amount / price
      elsif price.nil?
        price = amount / quantity
      end
      [ quantity, price, amount ]
    end

    # The average cost of a unit: what was applied (amountOriginal) over the
    # units held, for all of Pluggy's rows of the position. It costs the
    # opening lot of a position whose purchase no trade explains. Nil when a
    # row lacks either figure.
    def cost_basis(rows)
      purchases = rows.map { |row| reported_purchase(row) }
      return if purchases.any?(&:nil?)

      purchases.sum { |purchase| purchase[:amount] } / purchases.sum { |purchase| purchase[:quantity] }
    end

    def units_last_booked(security)
      provider_id = @pluggy_account.account_provider&.id
      return unless provider_id

      account.holdings.where(security: security, account_provider_id: provider_id)
        .where(date: ...@date).where("qty > 0").order(date: :desc).pick(:qty)
    end
end
