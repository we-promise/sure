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
# by amount and direction within SETTLEMENT_WINDOW_DAYS, a day's trades paid
# as one amount included) and the two are linked as a confirmed transfer. One
# with no bank side there (paid from another bank, older than the bank's
# history, or a connection with no bank account) stays as it is, with no
# transfer, where Sure's own matching can still pair it with any account.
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
        confirm_link(leg, unit.bank_entry) if unit.bank_entry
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
