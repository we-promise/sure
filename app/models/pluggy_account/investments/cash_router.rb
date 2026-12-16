# frozen_string_literal: true

# Books the cash side of a Pluggy investment container's trades and finds
# where the money went.
#
# A brokerage reports its own cash ledger (deposits, withdrawals, income),
# which other providers import as is. Pluggy investments hold no cash: a
# purchase is paid from, and a redemption paid to, an account elsewhere. So
# every trade comes with the cash entry a brokerage would have reported,
# labelled the same way: a Contribution brings a purchase's money in, a
# Withdrawal takes a redemption's out, and the account's cash stays at zero
# on every date.
#
# The other side is usually in a bank account of the same connection, which
# Sure already reads. Each cash entry is looked for there (SettlementMatching:
# by amount and direction within SETTLEMENT_WINDOW_DAYS, a day's purchases,
# or its redemptions, paid as one amount included). Amount and date alone
# also fit a Pix of the same value, so what is found is linked as a
# confirmed transfer only when Pluggy files the bank transaction under
# investments (#investment_move?); anything else is left as a suggestion
# for the user to confirm or reject. One with no bank side there (paid from
# another bank, older than the bank's history, or a connection with no bank
# account) stays as it is, with no transfer, where Sure's own matching can
# still pair it with any account.
#
# Entries the user worked on are theirs: a day is not combined over one, and
# a day already linked to its bank transaction stays linked whatever shows
# up later.
class PluggyAccount::Investments::CashRouter
  include SettlementMatching

  SOURCE = "pluggy"
  SETTLEMENT_WINDOW_DAYS = 4
  DAY_PREFIX = "day_"

  # The cash one trade moved, or a day's trades paid as one amount. `amount`
  # is the bank side's: positive for money that left the bank (a purchase),
  # negative for money that reached it (a redemption). `key` is the cash
  # entry's external id.
  Unit = Struct.new(:key, :kind, :date, :currency, :amount, :name, :extra, :members, :bank_entry, keyword_init: true)

  def initialize(pluggy_account, movements)
    @pluggy_account = pluggy_account
    @movements = movements
  end

  def route
    return unless account

    units = match_bank_transactions(build_units)
    units.each { |unit| settle(unit) }
    remove_days_no_longer_combined(units)
  end

  private

    def account
      @account ||= @pluggy_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def build_units
      @movements.reject { |movement| movement.amount.zero? }.map do |movement|
        Unit.new(key: movement.key, kind: :trade, date: movement.date, currency: movement.currency, amount: movement.amount,
                 name: movement.name, extra: movement.extra)
      end
    end

    # Books the unit's cash entry and links it to the bank side found for it.
    # A day's trades paid as one amount get one entry, in place of theirs.
    def settle(unit)
      Account.transaction do
        Array(unit.members).each { |member| offset_entry(member.key)&.destroy! }
        leg = import_adapter.import_transaction(
          external_id: unit.key,
          source: SOURCE,
          # Linked to a bank transaction, the two sides have to add up exactly.
          amount: unit.bank_entry ? -in_cents(unit) : -unit.amount,
          currency: unit.currency,
          date: unit.date,
          name: unit.name,
          investment_activity_label: unit.amount.positive? ? "Contribution" : "Withdrawal",
          # A brokerage withdrawal no transfer explains counts as spending. A
          # Pluggy investment's redemption always goes to an account, never
          # to spending, so until it is paired it is a funds movement.
          kind: unit.amount.positive? ? nil : "funds_movement",
          extra: unit.extra
        )
        next unless unit.bank_entry

        investment_move?(unit.bank_entry) ? confirm_link(leg, unit.bank_entry) : suggest_link(leg, unit.bank_entry)
      end
    rescue => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Pluggy could not book the cash of #{unit.key} on account #{@pluggy_account.id}",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, key: unit.key, error_class: e.class.name, error: e.message }
      )
    end

    # A pair Sure's own matching suggested before this run found it is the
    # same pair: it is confirmed rather than left waiting for the user.
    def confirm_link(leg, bank_entry)
      return unless link_transfer!(leg, bank_entry)

      transfer = leg.entryable.reload.transfer
      transfer.confirm! if transfer&.pending?
    end

    # Pluggy's category of the bank transaction: 03 is investments, 0306 the
    # interest and dividends they pay, which is income and no transfer.
    INVESTMENT_CATEGORY = /\A03(?!06)\d{6}\z/

    def investment_move?(bank_entry)
      bank_entry.entryable.extra&.dig("pluggy", "category_id").to_s.match?(INVESTMENT_CATEGORY)
    end

    # A pair found by amount and date alone waits for the user, as one of
    # Sure's own suggestions does. One they rejected is not suggested again.
    def suggest_link(leg, bank_entry)
      leg_transaction = leg.entryable
      bank_transaction = bank_entry.entryable
      return if leg_transaction.transfer || bank_transaction.transfer

      inflow, outflow = leg.amount.negative? ? [ leg_transaction, bank_transaction ] : [ bank_transaction, leg_transaction ]
      return if RejectedTransfer.exists?(inflow_transaction_id: inflow.id, outflow_transaction_id: outflow.id)

      Transfer.create!(inflow_transaction: inflow, outflow_transaction: outflow, status: "pending")
    rescue ActiveRecord::RecordInvalid => e
      transfer_link_failed(leg, bank_entry, e)
    end

    # A day already paid as one amount and linked to its bank transaction is
    # kept before its trades are looked for one by one: a later transaction
    # of one trade's amount would otherwise take that trade and undo the day.
    def match_bank_transactions(units)
      days = units.group_by { |unit| [ unit.date, unit.currency, day_side(unit) ] }.values.filter_map do |group|
        next unless group.size > 1

        day = day_unit(group)
        linked = linked_bank_entry(day.key, settlement_targets(day))
        next unless linked && linked.amount == in_cents(day)

        day.bank_entry = linked
        day
      end

      days + super(units - days.flat_map(&:members))
    end

    # A purchase and a redemption reach the bank as two transactions, never
    # as their difference.
    def day_side(unit)
      unit.amount.positive? ? :in : :out
    end

    # Combining replaces each trade's cash entry with the day's, so a day
    # with an entry the user worked on, or in a confirmed transfer, keeps one
    # entry per trade.
    def combinable_day?(units)
      units.none? { |unit| (entry = offset_entry(unit.key)) && worked_on?(entry) }
    end

    def worked_on?(entry)
      transaction = entry.entryable
      entry.protected_from_sync? || entry.notes.present? || entry.locked_attributes.present? ||
        entry.parent_entry_id.present? || entry.child_entries.exists? ||
        (transaction.locked_attributes.keys - %w[kind]).any? || transaction.taggings.exists? ||
        transaction.transfer&.confirmed?
    end

    # A day once paid as one amount whose trades now stand on their own (one
    # was corrected, or its bank transaction went away) loses its combined
    # entry: its trades have theirs again.
    def remove_days_no_longer_combined(units)
      dates = @movements.map(&:date).uniq
      return if dates.empty?

      account.entries
        .where(source: SOURCE, entryable_type: "Transaction", date: dates)
        .where("entries.external_id LIKE ?", "#{Entry.sanitize_sql_like(DAY_PREFIX)}%")
        .where.not(external_id: units.map(&:key))
        .destroy_all
    end

    def offset_account
      account
    end

    def offset_source
      SOURCE
    end

    def offset_external_id(key)
      key
    end

    def settlement_window_days
      SETTLEMENT_WINDOW_DAYS
    end

    # The connection's bank accounts in the unit's currency.
    def settlement_targets(unit)
      bank_accounts.select { |bank_account| bank_account.currency == unit.currency }
    end

    def bank_accounts
      @bank_accounts ||= @pluggy_account.pluggy_item.pluggy_accounts.includes(account_provider: :account)
        .filter_map(&:current_account)
        .select { |linked| linked.accountable_type == "Depository" && linked.id != account.id }
    end

    def day_unit(units)
      first = units.first
      amount = units.sum(&:amount)
      Unit.new(
        key: "#{DAY_PREFIX}#{first.date.iso8601}_#{first.currency}:#{amount.positive? ? 'in' : 'out'}",
        kind: :trade,
        date: first.date,
        currency: first.currency,
        amount: amount,
        name: units.map(&:name).uniq.join(" + "),
        members: units
      )
    end

    def transfer_link_failed(leg, other, error)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Pluggy could not link #{leg.external_id} to #{other.name} as a transfer",
        source: self.class.name,
        provider_key: "pluggy",
        family: @pluggy_account.pluggy_item.family,
        account_provider: @pluggy_account.account_provider,
        metadata: { pluggy_account_id: @pluggy_account.id, external_id: leg.external_id, error: error.message }
      )
    end
end
