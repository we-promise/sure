# Groups outflows with the inflows that paid them back (a shared bill and the
# friends' repayments), so the reimbursed part stops counting as spending and
# the repayments stop counting as income.
#
# The synced rows keep their amounts. Each outflow is split into the part the
# user kept, in its own category, and the reimbursed part, excluded and moved
# to the Reimbursement category. Each inflow is excluded and moved to that
# category too. Split parts always sum to the outflow, so account balances do
# not move, and reports already count split parts in place of their parent.
# Ungrouping unsplits the outflows and restores the inflows.
class Reimbursement < ApplicationRecord
  CANDIDATE_WINDOW = 90.days
  CANDIDATE_LIMIT = 50

  belongs_to :family
  has_many :reimbursement_entries, dependent: :delete_all
  has_many :entries, through: :reimbursement_entries

  class << self
    # @param entries [Array<Entry>] outflows and inflows, already authorized by the caller
    # @param shares [Hash{String => #to_d}] reimbursed amount per outflow entry id; when blank,
    #   the inflow total is spread over the outflows in proportion to their amounts
    # @raise [ActiveRecord::RecordInvalid] when the entries can't be grouped
    def group!(family:, entries:, shares: {})
      reimbursement = new(family: family)

      transaction do
        reimbursement.send(:apply!, entries, shares)
      end

      reimbursement
    end

    # Transactions in `scope` that could join a group with `entry`: same currency, within
    # CANDIDATE_WINDOW of its date, and none of what group! refuses.
    def candidates_for(entry, scope:)
      # A subquery, as access scopes can be DISTINCT, which refuses this ordering.
      Entry.where(id: scope.select(:id))
        .where(entryable_type: "Transaction", currency: entry.currency, excluded: false, parent_entry_id: nil)
        .where(date: (entry.date - CANDIDATE_WINDOW)..(entry.date + CANDIDATE_WINDOW))
        .where.not(id: entry.id)
        .where.not(id: ReimbursementEntry.select(:entry_id))
        .where.not(entryable_id: Transaction.where(kind: Transaction::TRANSFER_KINDS).select(:id))
        .where.not(entryable_id: Transfer.select(:inflow_transaction_id))
        .where.not(entryable_id: Transfer.select(:outflow_transaction_id))
        .excluding_split_parents
        .excluding_pending
        .includes(:account)
        .reverse_chronological
        .limit(CANDIDATE_LIMIT)
    end

    # The family's Reimbursement category, created on first use.
    def category_for(family)
      family.categories.find_or_create_by!(name: I18n.t("models.reimbursement.category_name")) do |category|
        category.color = Category::COLORS[1]
        category.lucide_icon = "handshake"
      end
    end
  end

  # Replaces the members with `entries`, under the same locks as group!.
  def regroup!(entries:, shares: {})
    self.class.transaction do
      lock_entries!(self.entries.to_a + entries)
      release!
      apply!(entries, shares)
    end
  end

  def ungroup!
    self.class.transaction do
      lock_entries!(entries.to_a)
      release!
      destroy!
    end
  end

  def outflow_members
    reimbursement_entries.select(&:outflow?)
  end

  def inflow_members
    reimbursement_entries.select(&:inflow?)
  end

  def reimbursed_total
    inflow_members.sum { |member| member.entry.amount.abs }
  end

  private
    def apply!(entries, shares)
      entries = lock_entries!(entries)
      outflows, inflows = entries.partition { |entry| entry.amount.positive? }

      validate_members!(entries, outflows, inflows)
      shares = allocate(outflows, inflows.sum { |entry| entry.amount.abs }, shares)

      save!
      category = self.class.category_for(family)

      outflows.each do |outflow|
        share = shares.fetch(outflow.id)
        reimbursement_entries.create!(entry: outflow, role: "outflow", share: share.positive? ? share : nil)
        split_outflow!(outflow, share, category) if share.positive?
      end

      inflows.each do |inflow|
        reimbursement_entries.create!(entry: inflow, role: "inflow", previous_category_id: inflow.entryable.category_id)
        inflow.update!(excluded: true)
        inflow.mark_user_modified!
        inflow.entryable.update!(category: category)
        inflow.entryable.lock_attr!(:category_id)
      end
    end

    # Undoes apply! and drops the members, leaving the reimbursement row. The members go
    # first: Entry refuses to count a grouped entry again while it is still a member.
    def release!
      members = reimbursement_entries.includes(entry: :entryable).to_a
      reimbursement_entries.delete_all
      reimbursement_entries.reset

      members.each do |member|
        entry = member.entry

        if member.outflow?
          entry.unsplit! if entry.split_parent?
        else
          entry.update!(excluded: false)
          entry.entryable.update!(category_id: member.previous_category_id)
          entry.entryable.unlock_attr!(:category_id)
        end
      end
    end

    # The kept part comes first and keeps the outflow's category; the reimbursed part is
    # excluded so it counts nowhere. Both lock their category so rules leave them alone.
    def split_outflow!(outflow, share, category)
      txn = outflow.entryable
      shared = { name: outflow.name, merchant_id: txn.merchant_id, tag_ids: txn.tag_ids }
      kept = outflow.amount - share

      splits = []
      splits << shared.merge(amount: kept, category_id: txn.category_id) if kept.positive?
      splits << shared.merge(amount: share, category_id: category.id, excluded: true)

      outflow.split!(splits, lock_attributes: true)
    end

    # Takes the same transaction-then-entry row locks as bulk updates and transfer matching,
    # and returns the entries reloaded under them.
    def lock_entries!(entries)
      ids = entries.map(&:id).uniq
      Entry.lock_for_bulk_update!(ids)
      Entry.where(id: ids).includes(:account, entryable: :tags).to_a
    end

    def validate_members!(entries, outflows, inflows)
      fail_with!(:needs_outflow_and_inflow) if outflows.empty? || inflows.empty?
      fail_with!(:not_transactions) unless entries.all? { |entry| entry.entryable.is_a?(Transaction) }
      fail_with!(:different_family) unless entries.all? { |entry| entry.account.family_id == family_id }
      fail_with!(:mixed_currencies) unless entries.map(&:currency).uniq.one?
      fail_with!(:not_groupable) unless entries.all? { |entry| groupable?(entry) }

      if inflows.sum { |entry| entry.amount.abs } > outflows.sum(&:amount)
        fail_with!(:reimbursed_more_than_spent)
      end
    end

    def groupable?(entry)
      txn = entry.entryable

      !entry.excluded? && !entry.split_parent? && !entry.split_child? &&
        !txn.transfer? && txn.transfer.nil? && !txn.pending? &&
        !ReimbursementEntry.where(entry_id: entry.id).where.not(reimbursement_id: id).exists?
    end

    # @return [Hash{String => BigDecimal}] reimbursed amount per outflow id, summing to total
    def allocate(outflows, total, shares)
      shares = shares.to_h.transform_keys(&:to_s).compact_blank

      if shares.any?
        shares = outflows.to_h { |outflow| [ outflow.id, shares.fetch(outflow.id, 0).to_d ] }

        fail_with!(:invalid_shares) unless shares.values.sum == total
        fail_with!(:invalid_shares) if outflows.any? { |outflow| !shares[outflow.id].between?(0, outflow.amount) }

        return shares
      end

      precision = Money::Currency.new(outflows.first.currency).default_precision
      spent = outflows.sum(&:amount)
      allocated = 0

      # The last outflow takes the rounding remainder, so the shares sum to the inflow total.
      outflows.each_with_index.to_h do |outflow, index|
        share = index == outflows.size - 1 ? total - allocated : (total * outflow.amount / spent).round(precision)
        allocated += share
        [ outflow.id, share ]
      end
    end

    def fail_with!(reason)
      errors.add(:base, reason)
      raise ActiveRecord::RecordInvalid.new(self)
    end
end
