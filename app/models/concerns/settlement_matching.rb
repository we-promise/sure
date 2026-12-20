# Finds the bank-feed transactions that settle an investment account's cash
# movements.
#
# A provider whose investment account holds no cash books an offset entry
# there for each record that moved cash, and the money itself shows up in a
# bank account Sure already reads. For each such movement this looks for the
# bank transaction by amount (to the cent) and direction within the
# settlement window, including a day's trades settled as one amount. Links
# from earlier syncs are kept first, so a later look-alike can't take them.
#
# A unit is one movement to settle: it answers key, kind, date, currency and
# amount, and takes the bank entry found for it in bank_entry. The including
# class says where to look and how the offsets are stored:
#
#   offset_account             the investment account the offsets are in
#   offset_source              their entry source
#   offset_external_id(key)    an offset's external id, from its unit's key
#   settlement_window_days     how long after a movement its bank side may post
#   settlement_targets(unit)   the bank-fed accounts that may hold its bank side
#   day_unit(units)            one unit standing for a day's trades settled together
#   transfer_link_failed(leg, other, error)   what to log when a pair can't be linked
#
# It may also narrow which trades of a day are settled as one amount:
#
#   day_side(unit)             trades are combined only with those of the same side
#   combinable_day?(units)     whether these trades may be combined at all
module SettlementMatching
  extend ActiveSupport::Concern

  private

    # Links an entry on the investment account to its other side in another
    # account as a confirmed transfer. Confirming sets the kinds: money into
    # the portfolio counts as an investment contribution, money out of it as a
    # funds movement.
    def link_transfer!(leg, other)
      leg_transaction = leg.entryable
      other_transaction = other.entryable
      return false unless leg_transaction.is_a?(Transaction) && other_transaction.is_a?(Transaction)

      existing = leg_transaction.transfer
      return true if existing && [ existing.inflow_transaction_id, existing.outflow_transaction_id ].include?(other_transaction.id)
      # Already linked to something else (by you or Sure's matching), so leave it.
      return false if existing || other_transaction.transfer

      inflow, outflow = leg.amount.negative? ? [ leg_transaction, other_transaction ] : [ other_transaction, leg_transaction ]
      # If you unlinked this pair before, it stays unlinked.
      return false if RejectedTransfer.exists?(inflow_transaction_id: inflow.id, outflow_transaction_id: outflow.id)

      Transfer.create!(inflow_transaction: inflow, outflow_transaction: outflow, status: "confirmed").confirm!
      true
    rescue ActiveRecord::RecordInvalid => e
      transfer_link_failed(leg, other, e)
      false
    end

    def match_bank_transactions(units)
      claimed = Set.new
      matchable = units.select { |unit| settlement_targets(unit).any? }

      matchable.each do |unit|
        linked = linked_bank_entry(unit.key, settlement_targets(unit))
        next unless linked

        if linked.amount == in_cents(unit) && claimed.add?(linked.id)
          unit.bank_entry = linked
        else
          offset_entry(unit.key).entryable.transfer&.destroy!
        end
      end

      matchable.each do |unit|
        next if unit.bank_entry

        unit.bank_entry = find_bank_entry(unit, claimed)
        claimed << unit.bank_entry.id if unit.bank_entry
      end

      combine_days(units, claimed)
    end

    # Some brokers settle a day's trades as one net amount.
    def combine_days(units, claimed)
      groups = units.select { |unit| unit.kind == :trade && settlement_targets(unit).any? && unit.bank_entry.nil? }
        .group_by { |unit| [ settlement_targets(unit).map(&:id).sort, unit.date, unit.currency, day_side(unit) ] }
        .select { |_, group| group.size > 1 && combinable_day?(group) }

      groups.each_value do |group|
        day = day_unit(group)
        next if day.amount.zero?

        linked = linked_bank_entry(day.key, settlement_targets(day))
        day.bank_entry = linked if linked && linked.amount == in_cents(day) && claimed.add?(linked.id)
        day.bank_entry ||= find_bank_entry(day, claimed)
        next unless day.bank_entry

        claimed << day.bank_entry.id
        units = (units - group) + [ day ]
      end

      units
    end

    # A day's purchases and sales net into one amount unless the including
    # class tells them apart.
    def day_side(_unit)
      nil
    end

    def combinable_day?(_units)
      true
    end

    def find_bank_entry(unit, claimed)
      rejected = rejected_partner_ids(unit.key)

      Entry.where(account_id: settlement_targets(unit).map(&:id))
        .where(entryable_type: "Transaction", excluded: false, currency: unit.currency, amount: in_cents(unit))
        .where(date: (unit.date - 1)..(unit.date + settlement_window_days))
        .where.not(id: claimed.to_a)
        .includes(:entryable)
        .reject { |entry| entry.entryable.transfer.present? || rejected.include?(entry.entryable_id) }
        .min_by { |entry| [ (entry.date - unit.date).abs, entry.date ] }
    end

    def offset_entry(key)
      offset_account.entries.find_by(source: offset_source, external_id: offset_external_id(key))
    end

    # The other side of an offset entry's transfer, if it's in one of the accounts.
    def linked_bank_entry(key, targets)
      transfer = offset_entry(key)&.entryable&.transfer
      return unless transfer

      target_ids = targets.map(&:id)
      [ transfer.inflow_transaction, transfer.outflow_transaction ].map(&:entry).find { |entry| entry.account_id.in?(target_ids) }
    end

    def rejected_partner_ids(key)
      leg_transaction_id = offset_entry(key)&.entryable_id
      return Set.new unless leg_transaction_id

      RejectedTransfer.where(inflow_transaction_id: leg_transaction_id).pluck(:outflow_transaction_id).to_set |
        RejectedTransfer.where(outflow_transaction_id: leg_transaction_id).pluck(:inflow_transaction_id)
    end

    # Banks deal in whole cents, but a trade's amount (quantity x price + fee)
    # can come to a fraction of one.
    def in_cents(unit)
      unit.amount.round(Money::Currency.new(unit.currency).default_precision)
    end
end
