# Materializes budget and category rollover for a single budget chain:
# either a family's household budgets (user nil) or one member's personal
# budgets. Chains never mix — a personal budget only ever inherits from the
# same user's earlier personal budgets.
#
# The amount rolled into month n depends on month n-1, which depends on
# n-2. Computed lazily it would walk the whole chain on every budget render,
# so it is stored instead and recomputed in one forward pass whenever a
# budget is bootstrapped or an allocation changes.
class Budget::RolloverCalculator
  # Arbitrary namespace so the advisory lock below cannot collide with any
  # other pg_advisory_lock user in the application.
  LOCK_NAMESPACE = 1_920_231_276

  def initialize(family:, user:)
    @family = family
    @user = user
  end

  # The read-then-write below is not atomic on its own: two overlapping
  # recomputes for the same chain can both load it, and the one that started
  # first can land its now-stale carry on top of the other's. `update_only`
  # keeps that from touching allocations, but rolled_over_amount is the very
  # column this writes, so nothing else protects it. A transaction-scoped
  # advisory lock keyed on the chain serializes them.
  #
  # Taken after the cheap guard, so families that never enabled rollover pay
  # one query and never contend, and re-read under the lock because the chain
  # may have changed while we waited for it.
  def recompute!
    return if first_relevant_budget_date.nil?
    return if Rails.cache.read(inputs_cache_key) == inputs_fingerprint

    BudgetCategory.transaction do
      lock_chain!
      fingerprint = inputs_fingerprint
      from = first_relevant_budget_date
      wrote = from ? recompute_chain!(from) : false

      # Only a pass that changed nothing proves the stored amounts match these inputs.
      Rails.cache.write(inputs_cache_key, fingerprint) unless wrote
    end
  end

  # A shared insight may only count accounts visible to every member.
  # Rebuild its pool in memory without replacing the household's stored carry.
  def global_carry_for(budget, accounts:)
    return 0 unless budget.global_rollover? && budget.initialized?

    history = initialized_budgets.where("start_date < ?", budget.start_date).order(start_date: :desc)
    history.take_while { |month| month.global_rollover? && month.currency == budget.currency }
      .reverse_each.reduce(0) do |carry, month|
        month.income_statement_accounts = accounts
        month.rolled_over_amount = carry
        global_surplus(month)
      end
  end

  private
    attr_reader :family, :user

    # Round at each month boundary, before comparison or reuse. Otherwise
    # fractional FX amounts keep rewriting an already settled balance.
    def global_surplus(budget)
      [ budget.available_to_spend, 0 ].max.round(Budget.type_for_attribute("rolled_over_amount").scale)
    end

    def lock_chain!
      BudgetCategory.connection.execute(
        BudgetCategory.sanitize_sql_array(
          [ "SELECT pg_advisory_xact_lock(?, hashtext(?))", LOCK_NAMESPACE, chain_key ]
        )
      )
    end

    def chain_key
      "budget_rollover:#{family.id}:#{user&.id}"
    end

    def recompute_chain!(from)
      updates = []
      now = Time.current

      # category_id => [amount, currency]. A budget freezes its currency when
      # it is created, so a family that switches currency leaves a break in the
      # chain: the amounts on either side are not the same unit. Carrying the
      # raw number across would silently reinterpret it, so the carry stops
      # there and the next month starts from zero.
      #
      # A category deleted mid-chain takes its budget_categories rows with it
      # (Category has_many :budget_categories, dependent: :destroy), so it
      # simply drops out of `carry` — its history is gone, which is what
      # deleting a category means.
      carry = {}

      pool_changed = false
      surplus = 0
      previous_currency = nil
      chain(from).each do |budget|
        budget.income_statement_accounts = household_account_scope if user.nil?

        # A global pool uses net spending, including uncategorized expenses.
        # Neither kind of carry crosses a mode or currency boundary.
        incoming_pool = budget.global_rollover? && previous_currency == budget.currency ? surplus : 0
        if budget.rolled_over_amount != incoming_pool
          budget.update_columns(rolled_over_amount: incoming_pool, updated_at: now)
          pool_changed = true
        end
        surplus = budget.global_rollover? ? global_surplus(budget) : 0
        previous_currency = budget.currency

        next_carry = {}
        ring_fenced_children = ring_fenced_children_by_parent(budget)

        budget.budget_categories.each do |budget_category|
          # Subcategories that share their parent's budget have no allocation
          # of their own, so there is nothing for them to carry forward.
          next if budget_category.inherits_parent_budget?

          incoming = budget.global_rollover? ? 0 : incoming_carry(carry, budget_category)

          if budget_category[:rolled_over_amount] != incoming
            updates << budget_category.attributes.merge(
              "rolled_over_amount" => incoming,
              "updated_at" => now
            )
          end

          # Switching the toggle off has to stop the money in both directions.
          # Gating only what a month receives would let an opted-out month hand
          # its whole allocation to the next one that opts back in, so the
          # surplus a user meant to forfeit would reappear a month later.
          outgoing = if !budget.global_rollover? && budget_category.rollover_enabled?
            children = ring_fenced_children[budget_category.category_id] || []
            leftover_for(budget, budget_category, incoming, children)
          else
            0
          end

          next_carry[budget_category.category_id] = [ outgoing, budget_category.currency ]
        end

        carry = next_carry
      end

      # The full attribute set is what makes the INSERT branch legal
      # (budget_id, category_id and currency are NOT NULL), but only the two
      # rollover columns may be written on conflict: a concurrent request that
      # changed an allocation between our read and this write must not have it
      # clobbered by the stale value we loaded.
      if updates.any?
        BudgetCategory.upsert_all(updates, unique_by: :id, update_only: %w[rolled_over_amount updated_at])
      end

      pool_changed || updates.any?
    end

    def inputs_cache_key
      "#{chain_key}:inputs"
    end

    # Only what the chain reads. Rows are digested, not versioned by max(updated_at), so a
    # late-committing or update_all write still counts; family.updated_at moves with every sync.
    def inputs_fingerprint
      budgets = family.budgets.where(user_id: user&.id)
      accounts = user ? family.accounts.where(owner_id: user.id) : family.accounts

      [
        Date.current, # Scheduled entries become actual spending without a write.
        (digest_of(family.users.where(active: true).select(:id)) unless user),
        digest_of(budgets),
        digest_of(BudgetCategory.where(budget_id: budgets.select(:id))),
        digest_of(accounts.select(:id, :owner_id, :status, :exclude_from_reports)),
        digest_of(AccountShare.where(account_id: accounts.select(:id)).select(:id, :account_id, :user_id, :include_in_finances)),
        family.tax_advantaged_account_ids.sort.join(","),
        family.entries_cache_version,
        ExchangeRate.where(to_currency: budgets.select(:currency)).updated_at_version,
        family.updated_at.to_f
      ].join("|")
    end

    def digest_of(scope)
      scope.klass.unscoped.from(scope, :rows).pick(Arel.sql("md5(string_agg(rows::text, '|' ORDER BY rows.id))"))
    end

    # Earliest month this chain has anything to say about: rollover switched
    # on, or an amount left behind by a toggle that was switched off and
    # still needs clearing. nil -- the common case, families that never
    # turned rollover on -- costs one query and does nothing.
    def first_relevant_budget_date
      initialized_budgets
        .joins("LEFT JOIN budget_categories ON budget_categories.budget_id = budgets.id")
        .where("budgets.global_rollover OR budgets.rolled_over_amount <> 0 OR
                budget_categories.rollover_enabled OR budget_categories.rolled_over_amount <> 0")
        .minimum(:start_date)
    end

    # Walking back to `oldest_valid_budget_date` every time would read an
    # income statement per month for nothing: months before the first one
    # that uses rollover cannot change any stored amount. Start one
    # initialized month earlier than `from`, which is where its carry comes
    # from.
    def chain(from)
      seed = initialized_budgets.where("start_date < ?", from).maximum(:start_date)

      initialized_budgets
        .where("start_date >= ?", seed || from)
        .order(:start_date)
        .includes(budget_categories: :category)
    end

    # Only initialized budgets take part: a month the user never set up is a
    # gap in the chain, not a month budgeted at zero, so the carry crosses it
    # untouched (same semantics as Budget#most_recent_initialized_budget).
    def initialized_budgets
      family.budgets
        .where(user_id: user&.id)
        .where.not(budgeted_spending: nil)
    end

    def incoming_carry(carry, budget_category)
      return 0 unless budget_category.rollover_enabled?

      amount, currency = carry[budget_category.category_id]
      return 0 if amount.nil? || currency != budget_category.currency

      amount
    end

    # All household readers see the same carry. Neither the global pool nor
    # category balances may reveal spending from another member's private account.
    def household_account_scope
      @household_account_scope ||= Budget.household_rollover_accounts(family)
    end

    def ring_fenced_children_by_parent(budget)
      budget.budget_categories
        .select { |bc| bc.subcategory? && !bc.inherits_parent_budget? }
        .group_by { |bc| bc.category.parent_id }
    end

    # max(0, budgeted + rolled_over − actual): v1 only carries a surplus, a
    # negative balance stops at the month it happened in.
    def leftover_for(budget, budget_category, incoming, ring_fenced_children)
      budgeted = (budget_category[:budgeted_spending] || 0) + incoming
      actual = budget.budget_category_actual_spending(budget_category)

      # A parent's allocation already contains its ring-fenced subcategories'
      # allocations, and its actual spending already contains their spending.
      # Those subcategories carry their own surplus forward, so take them out
      # here rather than rolling the same money over twice.
      ring_fenced_children.each do |child|
        budgeted -= (child[:budgeted_spending] || 0)
        actual -= budget.budget_category_actual_spending(child)
      end

      [ budgeted - actual, 0 ].max.round(BudgetCategory.type_for_attribute("rolled_over_amount").scale)
    end
end
