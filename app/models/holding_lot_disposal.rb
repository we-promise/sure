# What one sale took from one lot, under a lot method (fifo, hifo or lifo). Written by the
# holdings materializer from the calculators' lot books; a sale's realized
# gain is read back from these rather than from the snapshot after it, which
# holds the cost of what remains.
class HoldingLotDisposal < ApplicationRecord
  belongs_to :account
  belongs_to :sale_entry, class_name: "Entry"
  belongs_to :lot_source_entry, class_name: "Entry", optional: true

  class << self
    # Replaces the disposals of the account's sales, within `security_ids`
    # when given. Scoped by the sales themselves, so a sale that moved to
    # another security is restated with it. Stores nothing when the account's
    # method was changed after `account` was loaded: the rows are then the old
    # method's, which the change dropped (Account#drop_lot_disposals), and the
    # sync it started stores the new one's.
    def store!(account, rows, security_ids: nil)
      # A relation, not the association: the association's delete_all would
      # nullify account_id rather than delete.
      scope = where(account: account)
      if security_ids
        sales = account.entries.where(entryable_type: "Trade", entryable_id: Trade.where(security_id: security_ids).select(:id))
        scope = scope.where(sale_entry_id: sales.select(:id))
      end

      transaction do
        # READ COMMITTED would let a request-initiated restate and a background
        # sync of the same account both delete, then both insert: duplicate
        # disposals whose cost sums exceed the sale. The account row lock
        # serialises the replace, as the family advisory lock does elsewhere.
        calculated_by = account.cost_basis_method
        account.lock!
        next if account.cost_basis_method != calculated_by

        scope.delete_all
        insert_all(rows) if rows.any?
      end
    end

    # The stored disposals of each of `trades`, by sale entry id, for the
    # trades whose account sells by lots and whose position's lots can be read
    # (HoldingLot.in_partition). Any other trade is absent: one in an average
    # account reads its basis from the holding snapshot, and a lot one has an
    # unknown gain. Expects each trade's entry and account loaded.
    def readable_by_sale(trades)
      by_lots = trades.select { |trade| trade.entry.account.cost_basis_by_lots? }
      return {} if by_lots.empty?

      readable = HoldingLot.in_partition(by_lots.map { |trade| trade.entry.account_id }.uniq, by_lots.map(&:security_id).uniq)
      sale_ids = by_lots.select { |trade| readable.include?([ trade.entry.account_id, trade.security_id ]) }.map { |trade| trade.entry.id }
      return {} if sale_ids.empty?

      where(sale_entry_id: sale_ids).group_by(&:sale_entry_id)
    end
  end
end
