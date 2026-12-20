# Keeps the investment account to just its shares when the money lives
# somewhere else (see SharesightAccount::CashSettings).
#
# Every record that moved cash in the investment account gets an opposite
# "Transfer" entry there, so the cash nets to zero all the way back through the
# history. If the money went to an account in Sure, we link that entry to the
# other side as a confirmed transfer:
# - If the account comes from a bank feed, the transaction's already there, so
#   we look for it (SettlementMatching). Anything not found is retried each
#   sync and reported once it's overdue.
# - If it's a manual account, we book the other side ourselves.
class SharesightAccount::CashRouter
  include SharesightAccount::TransferLinking

  OFFSET_PREFIX = "sharesight_offset_".freeze
  COUNTERPART_PREFIX = "sharesight_counterpart_".freeze

  # One offset entry, for one record or a day's trades settled together.
  Unit = Struct.new(:key, :kind, :date, :currency, :amount, :target, :leftover, :description, :bank_entry, keyword_init: true)

  attr_reader :notices, :touched_accounts

  def initialize(sharesight_account, movements)
    @sharesight_account = sharesight_account
    @movements = movements
    @notices = []
    # Manual settlement accounts this run booked counterparts into, or removed
    # stale counterparts from. Their stored balance changed, so they need
    # their own sync once the portfolio accounts are done.
    @touched_accounts = Set.new
  end

  def route
    return unless account

    units = match_bank_transactions(build_units)
    counterpart_ids = units.filter_map { |unit| settle(unit) }

    remove_stale_offsets(units)
    remove_stale_counterparts(counterpart_ids)
    report_unsettled(units)
  end

  private

    def account
      @account ||= @sharesight_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def build_units
      @movements.filter_map do |movement|
        destination = if movement.kind == :dividend
          @sharesight_account.dividend_destination_on(movement.date)
        else
          @sharesight_account.trade_destination_on(movement.date)
        end
        next if destination.nil? || destination == :skip || movement.amount.zero?

        # Opening balances never go near a bank, and a settlement account can
        # only settle in its own currency.
        target = destination if destination.is_a?(Account) && movement.matchable && destination.currency == movement.currency
        # A reinvested dividend's leftover is only linked if a bank feed shows
        # it arriving. We don't book it into a manual account on a guess.
        target = nil if movement.leftover && !bank_fed?(target)

        Unit.new(
          key: movement.key,
          kind: movement.kind,
          date: movement.date,
          currency: movement.currency,
          amount: movement.amount,
          target: target,
          leftover: movement.leftover,
          description: movement.description
        )
      end
    end

    def bank_fed?(target)
      target&.linked?
    end

    def offset_account
      account
    end

    def offset_source
      "sharesight"
    end

    def offset_external_id(key)
      "#{OFFSET_PREFIX}#{key}"
    end

    def settlement_window_days
      @sharesight_account.settlement_window_days
    end

    def settlement_targets(unit)
      bank_fed?(unit.target) ? [ unit.target ] : []
    end

    def day_unit(units)
      first = units.first
      Unit.new(
        key: "day_#{first.date.iso8601}_#{first.currency}",
        kind: :trade,
        date: first.date,
        currency: first.currency,
        amount: units.sum(&:amount),
        target: first.target,
        description: "Sharesight trades on #{first.date.iso8601}"
      )
    end

    # Books the offset entry and links it. Returns the counterpart's entry id if
    # we booked one in a manual account.
    def settle(unit)
      leg = import_adapter.import_transaction(
        external_id: "#{OFFSET_PREFIX}#{unit.key}",
        # Linked to an account, the two sides have to add up exactly, so use whole cents.
        amount: unit.target ? -in_cents(unit) : -unit.amount,
        currency: unit.currency,
        date: unit.date,
        name: offset_name(unit),
        source: "sharesight",
        investment_activity_label: "Transfer",
        allow_heuristic_matching: false,
        extra: { sharesight: { settles: unit.key } }
      )

      if unit.bank_entry
        link_transfer!(leg, unit.bank_entry)
        nil
      elsif unit.target && !bank_fed?(unit.target)
        counterpart = book_counterpart(unit)
        # A target that isn't bank-fed is a manual account by definition
        # (manual? is just !linked?), so no extra check is needed here.
        @touched_accounts << unit.target
        link_transfer!(leg, counterpart)
        counterpart.id
      end
    rescue => e
      DebugLogEntry.capture(
        category: "sync",
        level: "error",
        message: "SharesightAccount::CashRouter - Failed to settle #{unit.key}: #{e.message}",
        source: "sharesight",
        family: @sharesight_account.sharesight_item.family,
        provider_key: "sharesight"
      )
      nil
    end

    def offset_name(unit)
      return "Settled outside Sure" unless unit.target && (unit.bank_entry || !unit.leftover)

      unit.amount.positive? ? "Transfer from #{unit.target.name}" : "Transfer to #{unit.target.name}"
    end

    def book_counterpart(unit)
      Account::ProviderImportAdapter.new(unit.target).import_transaction(
        external_id: counterpart_external_id(unit),
        amount: in_cents(unit),
        currency: unit.currency,
        date: unit.date,
        name: unit.description,
        source: "sharesight",
        allow_heuristic_matching: false,
        extra: { sharesight: { settles: unit.key } }
      )
    end

    def counterpart_external_id(unit)
      "#{COUNTERPART_PREFIX}#{@sharesight_account.id}_#{unit.key}"
    end

    def remove_stale_offsets(units)
      current = units.map { |unit| "#{OFFSET_PREFIX}#{unit.key}" }

      account.entries
        .where(source: "sharesight")
        .where("entries.external_id LIKE ?", "#{Entry.sanitize_sql_like(OFFSET_PREFIX)}%")
        .where.not(external_id: current)
        .destroy_all
    end

    # By entry id, since a counterpart keeps its external id when the settlement
    # account changes, and the old account's copy has to go.
    def remove_stale_counterparts(current)
      stale = Entry.joins(:account)
        .where(accounts: { family_id: account.family_id }, source: "sharesight")
        .where("entries.external_id LIKE ?", "#{Entry.sanitize_sql_like("#{COUNTERPART_PREFIX}#{@sharesight_account.id}_")}%")
        .where.not(id: current)

      # The old settlement account's copy goes with the counterpart, so its
      # balance changes too — whether it is still a manual account or has
      # since been linked to a bank feed.
      Account.where(id: stale.distinct.pluck(:account_id)).each do |old_account|
        @touched_accounts << old_account
      end

      stale.destroy_all
    end

    def report_unsettled(units)
      units.each do |unit|
        next unless bank_fed?(unit.target) && unit.bank_entry.nil? && !unit.leftover && unit.date + settlement_window_days < Date.current

        @notices << {
          message: I18n.t(
            unit.amount.positive? ? "sharesight_accounts.notices.unsettled_debit" : "sharesight_accounts.notices.unsettled_credit",
            amount: Money.new(unit.amount.abs, unit.currency).format,
            account: unit.target.name,
            description: unit.description,
            date: I18n.l(unit.date)
          ),
          severity: "warning"
        }
      end
    end
end
