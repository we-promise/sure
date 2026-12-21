# Refund suggestions: after a sync, money coming in that looks like the refund
# of one earlier purchase gets a pending Refund, which the user confirms or
# turns down ("Not a refund", remembered in RejectedRefund). Off unless the
# family turns on `refund_suggestions_enabled`. A pending link changes no
# report, list figure or category until it is confirmed.
#
# A suggestion needs a single purchase with the same amount and currency,
# dated up to LOOKBACK before the refund, and a sign that both sides are the
# same shop: the same merchant or, within one account, the same name once bank
# noise is stripped (Transaction::LabelNormalizer). Across two accounts a name
# is no such sign: banks label both sides of a transfer alike, in wording that
# differs by bank and language. An inflow with two such purchases, or a
# purchase two inflows could refund, gets none. At least one member must be
# able to write to both accounts, or nobody could answer it. An open
# suggestion is held to the same rules on every run.
#
# A pair in two accounts a few days apart also fits a transfer suggestion
# (Family::AutoTransferMatchable), which compares amounts and dates only. The
# refund suggestion knows more, so it takes the pair: it replaces a pending
# transfer suggestion nobody touched, and holds its legs until answered. A
# confirmed transfer is never touched.
module Family::AutoRefundMatchable
  extend ActiveSupport::Concern

  LOOKBACK = 365.days

  included do
    # Turning suggestions on looks through the history once; turning them off
    # removes the open ones.
    after_update_commit -> { AutoMatchRefundsJob.perform_later(self) }, if: -> { saved_change_to_refund_suggestions_enabled? && refund_suggestions_enabled? }
    after_update :clear_refund_suggestions!, if: -> { saved_change_to_refund_suggestions_enabled? && !refund_suggestions_enabled? }
  end

  # Suggests refunds for inflows dated on or after `on_or_after` (the last
  # LOOKBACK days when nil), and drops pending suggestions that no longer hold.
  # With `account`, only pairs with a side in that account are suggested, for a
  # sync that changed nothing in the others.
  # While the setting is off, removes any suggestion a run that was underway
  # when it was turned off still made.
  def auto_match_refunds!(account: nil, on_or_after: nil)
    return clear_refund_suggestions! unless refund_suggestions_on?

    drop_stale_refund_suggestions!
    open_pairs = pending_refund_suggestions.pluck(:inflow_transaction_id, :outflow_transaction_id)
    pairs = refund_suggestion_pairs(account:, on_or_after: on_or_after || LOOKBACK.ago.to_date) - open_pairs
    pairs.each do |inflow_id, outflow_id|
      Refund.transaction(requires_new: true) do
        raise ActiveRecord::Rollback unless displace_transfer_suggestions!([ inflow_id, outflow_id ])

        Refund.lock_legs(inflow_id, outflow_id)
        # The setting, the pair and its transfers, read again: any may have
        # changed since they were read. A transfer suggested meanwhile keeps
        # the pair until the next run replaces it.
        still_holds = refund_suggestions_on? && valid_refund_pairs([ inflow_id ], [ outflow_id ]).any? &&
          Transfer.uncached { transfers_holding([ inflow_id, outflow_id ]).none? }
        raise ActiveRecord::Rollback unless still_holds

        Refund.create!(inflow_transaction_id: inflow_id, outflow_transaction_id: outflow_id, status: "pending")
      end
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
      # A link or a change that landed since the candidates were read, or a
      # transfer or leg being changed right now: skip it; the next run looks
      # again.
      next
    end
  end

  # Turning suggestions off removes the open ones; confirmed links stay.
  def clear_refund_suggestions!
    pending_refund_suggestions.find_each { |link| remove_suggestion!(link) }
  end

  private
    # The stored setting: this instance may predate a change to it.
    def refund_suggestions_on?
      Family.uncached { Family.where(id: id).pick(:refund_suggestions_enabled) }
    end

    def pending_refund_suggestions
      Refund.pending.where(inflow_transaction_id: transactions.select(:id))
    end

    # Locks the legs before the link, the order a split takes them. Leaves a
    # suggestion that was confirmed or removed meanwhile.
    def remove_suggestion!(link)
      Refund.transaction do
        Refund.lock_legs(link.inflow_transaction_id, link.outflow_transaction_id)
        Refund.pending.lock.find_by(id: link.id)&.destroy!
      end
    end

    # Removes the pending transfer suggestions holding either leg, so the
    # refund suggestion can take their place. Only ones nobody touched go
    # (displaceable_transfer_sql: pending, standard kinds, no fee or notes),
    # and none is recorded as rejected: the user never judged it. False when
    # a transfer still holds a leg afterwards.
    #
    # Transfers are locked before the legs, the order a confirm takes them,
    # and without waiting: a transfer held elsewhere is being answered.
    def displace_transfer_suggestions!(leg_ids)
      Transfer.uncached do
        locked_ids = transfers_holding(leg_ids).order(:id).lock("FOR UPDATE NOWAIT").pluck(:id)
        return true if locked_ids.empty?

        Transfer.where(id: locked_ids).where(displaceable_transfer_sql("transfers", cross_currency: false)).order(:id).each(&:destroy!)
        Transfer.where(id: locked_ids).none?
      end
    end

    def transfers_holding(leg_ids)
      Transfer.where(inflow_transaction_id: leg_ids).or(Transfer.where(outflow_transaction_id: leg_ids))
    end

    # The pairs to suggest for inflows dated on or after `on_or_after`, with a
    # side in `account` when given. A rival from before then or in another
    # account still makes a pair ambiguous, so both sides of the pairs found
    # are weighed against every candidate.
    def refund_suggestion_pairs(account:, on_or_after:)
      matches = refund_suggestion_matches(account:, on_or_after:)
      return [] if matches.empty?

      valid = valid_refund_pairs(matches.map(&:inflow_transaction_id).uniq, matches.map(&:outflow_transaction_id).uniq)
      valid & matches.map { |row| [ row.inflow_transaction_id, row.outflow_transaction_id ] }
    end

    # The pairs among these transactions that hold as a suggestion now,
    # weighed against every other candidate for either side.
    def valid_refund_pairs(inflow_ids, outflow_ids)
      matches = Entry.uncached { refund_suggestion_matches(inflow_ids:) + refund_suggestion_matches(outflow_ids:) }
      inflows, outflows = inflow_ids.to_set, outflow_ids.to_set
      unique_refund_pairs(matches).select { |inflow_id, outflow_id| inflows.include?(inflow_id) && outflows.include?(outflow_id) }
    end

    # Unique both ways: one purchase per inflow and one inflow per purchase.
    def unique_refund_pairs(matches)
      pairs = matches.map { |row| [ row.inflow_transaction_id, row.outflow_transaction_id ] }.uniq
      purchases = pairs.map(&:first).tally
      inflows = pairs.map(&:last).tally
      pairs.select { |inflow_id, outflow_id| purchases[inflow_id] == 1 && inflows[outflow_id] == 1 }
    end

    def refund_suggestion_matches(account: nil, on_or_after: nil, inflow_ids: nil, outflow_ids: nil)
      binds = {
        family_id: id, account_id: account&.id, on_or_after:, lookback_days: LOOKBACK.in_days.to_i,
        filter_inflows: !inflow_ids.nil?, inflow_ids: inflow_ids.presence || [ nil ],
        filter_outflows: !outflow_ids.nil?, outflow_ids: outflow_ids.presence || [ nil ]
      }
      Entry.find_by_sql([ refund_suggestion_candidates_sql, binds ]).select { |row| same_merchant_or_name?(row) }
    end

    def same_merchant_or_name?(row)
      same_shop?(
        merchant_ids: [ row.inflow_merchant_id, row.outflow_merchant_id ],
        account_ids: [ row.inflow_account_id, row.outflow_account_id ],
        names: [ row.inflow_name, row.outflow_name ]
      )
    end

    def same_shop?(merchant_ids:, account_ids:, names:)
      return true if merchant_ids.first.present? && merchant_ids.first == merchant_ids.last
      return false unless account_ids.first == account_ids.last

      labels = names.map { |name| Transaction::LabelNormalizer.normalize(name.to_s).name.to_s.downcase.squish }
      labels.first.present? && labels.first == labels.last
    end

    # A pending suggestion that wouldn't be made today goes away: a side
    # changed, another purchase or refund matches as well, or the link's own
    # rules would refuse it.
    def drop_stale_refund_suggestions!
      links = pending_refund_suggestions.includes(inflow_transaction: :entry, outflow_transaction: :entry).to_a
      return if links.empty?

      valid = valid_refund_pairs(links.map(&:inflow_transaction_id).uniq, links.map(&:outflow_transaction_id).uniq).to_set
      links.each do |link|
        remove_suggestion!(link) unless valid.include?([ link.inflow_transaction_id, link.outflow_transaction_id ]) && link.confirmable?
      end
    end

    # Inflow/outflow pairs with the same amount and currency, the purchase
    # dated up to the lookback before the refund, neither side a transfer (a
    # transfer suggestion nobody touched doesn't count), split parent, excluded
    # or pending, the inflow not linked yet, the purchase not refunded yet,
    # the pair never turned down, and a member able to write to both accounts.
    # A leg of an open suggestion is still a candidate, so one that turns out
    # to have a rival is seen as ambiguous.
    def refund_suggestion_candidates_sql
      eligible = lambda do |t, e, a|
        <<~SQL.squish
          #{a}.family_id = :family_id AND #{a}.status IN ('draft', 'active')
          AND #{e}.excluded = false
          AND #{t}.kind IN ('standard', 'one_time', 'refund')
          AND #{Transaction.not_pending_sql(t)}
          AND NOT EXISTS (SELECT 1 FROM entries split_child WHERE split_child.parent_entry_id = #{e}.id)
          AND NOT EXISTS (SELECT 1 FROM transfers tr WHERE (tr.inflow_transaction_id = #{t}.id OR tr.outflow_transaction_id = #{t}.id)
            AND NOT #{displaceable_transfer_sql("tr", cross_currency: false)})
        SQL
      end

      <<~SQL
        SELECT
          t_in.id AS inflow_transaction_id, t_out.id AS outflow_transaction_id,
          t_in.merchant_id AS inflow_merchant_id, t_out.merchant_id AS outflow_merchant_id,
          e_in.name AS inflow_name, e_out.name AS outflow_name, e_in.date AS inflow_date,
          e_in.account_id AS inflow_account_id, e_out.account_id AS outflow_account_id
        FROM entries e_in
        JOIN transactions t_in ON t_in.id = e_in.entryable_id AND e_in.entryable_type = 'Transaction'
        JOIN accounts a_in ON a_in.id = e_in.account_id
        JOIN entries e_out ON e_out.entryable_type = 'Transaction'
          AND e_out.amount = -e_in.amount AND e_out.currency = e_in.currency
          AND e_out.date <= e_in.date AND e_out.date >= e_in.date - :lookback_days
        JOIN transactions t_out ON t_out.id = e_out.entryable_id
        JOIN accounts a_out ON a_out.id = e_out.account_id
        WHERE e_in.amount < 0 AND (:on_or_after IS NULL OR e_in.date >= :on_or_after)
          AND (:account_id IS NULL OR e_in.account_id = :account_id OR e_out.account_id = :account_id)
          AND (:filter_inflows = FALSE OR t_in.id IN (:inflow_ids))
          AND (:filter_outflows = FALSE OR t_out.id IN (:outflow_ids))
          AND #{eligible.call("t_in", "e_in", "a_in")}
          AND #{eligible.call("t_out", "e_out", "a_out")}
          AND NOT EXISTS (SELECT 1 FROM refunds rf WHERE rf.status = 'confirmed' AND rf.inflow_transaction_id = t_in.id)
          AND NOT EXISTS (SELECT 1 FROM refunds rf WHERE rf.status = 'confirmed' AND rf.outflow_transaction_id = t_out.id)
          AND NOT EXISTS (SELECT 1 FROM rejected_refunds rr WHERE rr.inflow_transaction_id = t_in.id AND rr.outflow_transaction_id = t_out.id)
          AND EXISTS (
            SELECT 1 FROM users writers
            WHERE writers.family_id = :family_id AND #{writer_can_write_sql("a_in")} AND #{writer_can_write_sql("a_out")}
          )
      SQL
    end
end
