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

  # Raised by regroup! and ungroup! when the caller may not change every member.
  class NotAuthorized < StandardError; end

  belongs_to :family
  # The category grouping moved entries to, kept so ungrouping recognises it after a rename.
  belongs_to :category, optional: true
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
    # CANDIDATE_WINDOW of its date, and none of what group! refuses. The closest dates come
    # first, as a repayment usually follows its expense; `search` narrows by name to reach
    # the rest when there are more than CANDIDATE_LIMIT.
    def candidates_for(entry, scope:, search: nil)
      # A subquery, as access scopes can be DISTINCT, which refuses this ordering.
      candidates = Entry.where(id: scope.select(:id))
        .where(entryable_type: "Transaction", currency: entry.currency, excluded: false, parent_entry_id: nil)
        .where.not(amount: 0)
        .where(date: (entry.date - CANDIDATE_WINDOW)..(entry.date + CANDIDATE_WINDOW))
        .where.not(id: entry.id)
        .where.not(id: ReimbursementEntry.select(:entry_id))
        .where.not(entryable_id: Transaction.where(kind: Transaction::TRANSFER_KINDS).select(:id))
        .where.not(entryable_id: Transfer.select(:inflow_transaction_id))
        .where.not(entryable_id: Transfer.select(:outflow_transaction_id))
        .excluding_split_parents
        .excluding_pending
        .includes(:account)
        .order(Arel.sql(sanitize_sql_array([ "ABS(entries.date - ?::date)", entry.date ])), date: :desc, id: :desc)
        .limit(CANDIDATE_LIMIT)

      candidates = candidates.where("entries.name ILIKE ?", "%#{sanitize_sql_like(search)}%") if search.present?
      candidates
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
  #
  # @param authorize [Proc] called with the current members and `entries` once they are
  #   locked; returning false raises NotAuthorized. Checking under the lock
  #   means a concurrent regroup can't slip in a member the caller never checked.
  def regroup!(entries:, shares: {}, authorize: ->(_) { true })
    self.class.transaction do
      lock_members!(entries, authorize)
      kept_parts = kept_part_attributes
      inflow_states = inflow_member_states
      release!
      apply!(entries, shares, kept_parts, inflow_states)
    end
  end

  def ungroup!(authorize: ->(_) { true })
    self.class.transaction do
      lock_members!([], authorize)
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

  # The members whose entries are in `scope` (what the viewer may see), inflows last.
  def members_in(scope)
    reimbursement_entries.where(entry_id: scope.select(:id)).includes(entry: :account)
      .sort_by { |member| [ member.inflow? ? 1 : 0, member.entry.date ] }
  end

  private
    # @param kept_parts [Hash{String => Hash}] split attributes of a previous kept part per
    #   outflow id, so a regroup keeps what the user changed on it
    # @param inflow_states [Hash{String => Hash}] see inflow_member_states
    def apply!(entries, shares, kept_parts = {}, inflow_states = {})
      requested_ids = entries.map(&:id).uniq
      entries = lock_entries!(requested_ids)
      # One deleted since it was picked would otherwise leave a different group than asked for.
      fail_with!(:entries_changed) unless entries.size == requested_ids.size

      outflows, inflows = entries.partition { |entry| entry.amount.positive? }

      validate_members!(entries, outflows, inflows)
      shares = allocate(outflows, inflows.sum { |entry| entry.amount.abs }, shares)

      self.category ||= self.class.category_for(family)
      save!

      outflows.each do |outflow|
        share = shares.fetch(outflow.id)
        reimbursement_entries.create!(entry: outflow, role: "outflow", share: share.positive? ? share : nil, previous_user_modified: outflow.user_modified?)
        split_outflow!(outflow, share, category, kept_parts[outflow.id]) if share.positive?
      end

      inflows.each do |inflow|
        state = inflow_states[inflow.id]
        reimbursement_entries.create!(
          entry: inflow,
          role: "inflow",
          previous_category_id: state ? state[:previous_category_id] : inflow.entryable.category_id,
          previous_category_locked: state ? state[:previous_category_locked] : inflow.entryable.locked?(:category_id),
          previous_user_modified: state ? state[:previous_user_modified] : inflow.user_modified?
        )
        inflow.update!(excluded: true)
        inflow.mark_user_modified!
        next if state&.dig(:category_overridden)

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
          # Only a positive share split the outflow. A grouped outflow can't be split any
          # other way, so the check is for an outflow whose split was already removed.
          entry.unsplit! if member.share && entry.split_parent?
          # split! marks the outflow user_modified; undo only that.
          entry.update!(user_modified: member.previous_user_modified?)
        else
          entry.update!(excluded: false, user_modified: member.previous_user_modified?)
          restore_category!(entry.entryable, member)
        end
      end
    end

    # A category the user picked while the repayment was grouped stays; only the
    # Reimbursement category grouping set is undone, with the lock it replaced.
    def restore_category!(txn, member)
      return unless txn.category_id == category_id

      txn.update!(category_id: member.previous_category_id)
      txn.unlock_attr!(:category_id) unless member.previous_category_locked?
    end

    # How each grouped inflow was before it was first grouped, and whether the user has since
    # given it a category of their own, by inflow id. A regroup carries both over, so an inflow
    # that stays keeps its original restore state and its chosen category.
    def inflow_member_states
      reimbursement_entries.select(&:inflow?).to_h do |member|
        [ member.entry_id, {
          previous_category_id: member.previous_category_id,
          previous_category_locked: member.previous_category_locked?,
          previous_user_modified: member.previous_user_modified?,
          category_overridden: member.entry.entryable.category_id != category_id
        } ]
      end
    end

    # What the user can change on each outflow's kept part, by outflow id.
    def kept_part_attributes
      outflow_ids = reimbursement_entries.select(&:outflow?).map(&:entry_id)

      Entry.where(parent_entry_id: outflow_ids, excluded: false).includes(entryable: :tags).to_h do |part|
        txn = part.entryable
        [ part.parent_entry_id, { name: part.name, notes: part.notes, category_id: txn.category_id, merchant_id: txn.merchant_id, tag_ids: txn.tag_ids } ]
      end
    end

    # The kept part comes first and keeps the outflow's category, or what the user set on
    # the previous kept part; the reimbursed part is excluded so it counts nowhere. Both
    # lock their category so rules leave them alone.
    def split_outflow!(outflow, share, category, kept_part = nil)
      txn = outflow.entryable
      shared = { name: outflow.name, merchant_id: txn.merchant_id, tag_ids: txn.tag_ids }
      kept = outflow.amount - share

      splits = []
      splits << shared.merge(category_id: txn.category_id).merge(kept_part || {}).merge(amount: kept) if kept.positive?
      splits << shared.merge(amount: share, category_id: category.id, excluded: true)

      parts = outflow.split!(splits, lock_attributes: true)

      # split! falls back to the outflow's merchant for a blank one; a merchant the user
      # cleared on the kept part stays cleared.
      parts.first.entryable.update!(merchant_id: nil) if kept.positive? && kept_part && kept_part[:merchant_id].nil?
    end

    # Locks this group, so membership changes take turns, then its current members, their
    # split parts (read for kept_part_attributes and then replaced) and `entries`, and checks
    # `authorize` against the members and `entries`.
    def lock_members!(entries, authorize)
      member_ids = reimbursement_entries.pluck(:entry_id)
      # Accounts before the group, the order account deletion takes them in.
      lock_accounts!(member_ids + entries.map(&:id))
      lock!
      member_ids = reimbursement_entries.pluck(:entry_id)
      part_ids = Entry.where(parent_entry_id: member_ids).pluck(:id)
      Entry.lock_for_bulk_update!(member_ids + part_ids + entries.map(&:id))

      locked = Entry.where(id: member_ids + entries.map(&:id)).includes(:account, entryable: :tags).to_a
      raise NotAuthorized unless authorize.call(locked)
    end

    # Takes the same transaction-then-entry row locks as bulk updates and transfer matching,
    # and returns the entries reloaded under them.
    def lock_entries!(ids)
      ids = ids.uniq
      lock_accounts!(ids)
      Entry.lock_for_bulk_update!(ids)
      Entry.where(id: ids).includes(:account, entryable: :tags).to_a
    end

    # Shares the entries' account rows, which Account#destroy_later locks to mark an account
    # for deletion: a group can't form while an account is being marked, and validate_members!
    # then sees the mark.
    def lock_accounts!(entry_ids)
      Account.where(id: Entry.where(id: entry_ids).select(:account_id)).order(:id).lock("FOR SHARE").pluck(:id)
    end

    def validate_members!(entries, outflows, inflows)
      fail_with!(:zero_amount) if entries.any? { |entry| entry.amount.zero? }
      fail_with!(:needs_outflow_and_inflow) if outflows.empty? || inflows.empty?
      fail_with!(:account_pending_deletion) if entries.any? { |entry| entry.account.pending_deletion? }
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

    # @return [Hash{String => BigDecimal}] reimbursed amount per outflow id, each between zero
    #   and the outflow's amount and summing to total
    def allocate(outflows, total, shares)
      # Only selected outflows count: a share typed for an unticked one doesn't switch
      # the group to explicit shares.
      shares = shares.to_h.transform_keys(&:to_s).compact_blank.slice(*outflows.map(&:id))
      self.explicit_shares = shares.any?
      shares = explicit_shares? ? given_shares(outflows, shares) : proportional_shares(outflows, total)

      fail_with!(:invalid_shares) unless shares.values.sum == total
      fail_with!(:invalid_shares) if outflows.any? { |outflow| !shares[outflow.id].between?(0, outflow.amount) }

      shares
    end

    # Shares the amount columns can't store would be rounded on save, and the split
    # parts would no longer add up to their outflow.
    def given_shares(outflows, shares)
      shares = outflows.to_h { |outflow| [ outflow.id, shares.fetch(outflow.id, 0).to_d ] }
      fail_with!(:invalid_shares) if shares.values.any? { |share| share.round(Entry::SplitParts::AMOUNT_SCALE) != share }
      shares
    end

    # Each outflow gets its proportion of the total rounded down to the currency's minor
    # unit (at most the amount columns' scale), and what that leaves goes a unit at a time
    # to the largest rounding losses. Rounding down keeps every share within its outflow,
    # and the shares sum to the total exactly.
    def proportional_shares(outflows, total)
      scale = [ Money::Currency.new(outflows.first.currency).default_precision, Entry::SplitParts::AMOUNT_SCALE ].min
      unit = BigDecimal(10)**-scale
      spent = outflows.sum(&:amount)

      exact = outflows.to_h { |outflow| [ outflow.id, total * outflow.amount / spent ] }
      shares = exact.transform_values { |share| share.floor(scale) }
      left = total - shares.values.sum

      # A total with more decimals than the minor unit leaves a remainder smaller than a
      # unit, which the second pass places wherever there is room.
      by_loss = outflows.sort_by { |outflow| [ -(exact[outflow.id] - shares[outflow.id]), outflow.id ] }
      [ unit, nil ].each do |step|
        by_loss.each do |outflow|
          add = [ left, outflow.amount - shares[outflow.id], step ].compact.min
          next unless add.positive?

          shares[outflow.id] += add
          left -= add
        end
      end

      shares
    end

    def fail_with!(reason)
      errors.add(:base, reason)
      raise ActiveRecord::RecordInvalid.new(self)
    end
end
