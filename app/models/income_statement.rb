require "digest/md5"

class IncomeStatement
  include Monetizable

  monetize :median_expense, :median_income

  attr_reader :family, :user

  # `accounts:` overrides the account scope entirely (e.g. a personal
  # budget's "owned accounts only" view) instead of inferring it from
  # `user.finance_accounts`. `user` is still kept for cache-key/estimate
  # purposes when both are given.
  def initialize(family, user: nil, accounts: nil)
    @family = family
    @user = user || Current.user
    @accounts = accounts
  end

  def totals(transactions_scope: nil, date_range:)
    # Default to excluding pending transactions from budget/analytics calculations
    # Pending transactions shouldn't affect budget totals until they post
    transactions_scope ||= family.transactions.visible.excluding_pending.merge(Entry.excluding_scheduled)

    result = totals_query(transactions_scope: transactions_scope, date_range: date_range)

    total_income = result.select { |t| t.classification == "income" }.sum(&:total)
    total_expense = result.select { |t| t.classification == "expense" }.sum(&:total)
    total_invested = result.select { |t| t.classification == "investment" }.sum(&:total)

    ScopeTotals.new(
      transactions_count: result.sum(&:transactions_count),
      income_money: Money.new(total_income, family.currency),
      expense_money: Money.new(total_expense, family.currency),
      invested_money: Money.new(total_invested, family.currency)
    )
  end

  # Income/expense sums per calendar month over the period, computed in a
  # single query. Returns a hash of { Date (first of month) => { income:, expense:,
  # income_converted:, expense_converted: } } with BigDecimal sums, and whether
  # any entry in each sum had a rate to the family currency. Used by the reports
  # trends chart and the dashboard money flow bars. `account_ids` narrows the
  # sums to those accounts, matching `totals_for`.
  def monthly_income_expense_totals(period:, account_ids: nil)
    key = [ period_cache_key(period), Array(account_ids).map(&:to_s).sort ]
    @monthly_income_expense_totals ||= {}
    @monthly_income_expense_totals[key] ||= begin
      scope = period_transactions(period)
      scope = scope.where(entries: { account_id: account_ids }) if account_ids.present?
      rows = monthly_totals_query(
        transactions_scope: scope,
        date_range: period.date_range
      )

      rows.group_by(&:month).transform_values do |month_rows|
        income_rows = month_rows.select { |r| r.classification == "income" }
        expense_rows = month_rows.select { |r| r.classification == "expense" }

        {
          income: income_rows.sum { |r| r.total.to_d },
          expense: expense_rows.sum { |r| r.total.to_d },
          income_converted: income_rows.any?(&:any_converted),
          expense_converted: expense_rows.any?(&:any_converted)
        }
      end
    end
  end

  def expense_totals(period: Period.current_month, tag_ids: nil)
    # Memoized per instance so callers that also invoke `net_category_totals`
    key = period_total_cache_key(period, tag_ids)
    @expense_totals_by_period ||= {}
    return @expense_totals_by_period[key] if @expense_totals_by_period.key?(key)
    @expense_totals_by_period[key] = build_period_total(classification: "expense", period: period, tag_ids: tag_ids)
  end

  # The part of expense_totals that paid the family's bills: the same
  # filters, currency conversion and roll-up into parent categories, so the
  # two subtract cleanly. A payment counts once at its entry's amount, however
  # many occurrences it settles. A payment that was split counts through its
  # children, so only the parts that are spending, each in its own category.
  def bill_expense_totals(period: Period.current_month)
    key = period_cache_key(period)
    @bill_expense_totals_by_period ||= {}
    return @bill_expense_totals_by_period[key] if @bill_expense_totals_by_period.key?(key)

    paying_bills = Entry.where(entryable_type: "Transaction")
                        .with_split_children(RecurringAllocation.to_family_bills(family).select(:entry_id))
                        .select(:entryable_id)
    rows = totals_query(
      transactions_scope: family.transactions.visible.excluding_pending.merge(Entry.excluding_scheduled)
                                .in_period(period).where(id: paying_bills),
      date_range: period.date_range,
      freshness: bill_allocations_version
    )
    @bill_expense_totals_by_period[key] = build_period_total(classification: "expense", period: period, rows: rows)
  end

  def income_totals(period: Period.current_month, tag_ids: nil)
    key = period_total_cache_key(period, tag_ids)
    @income_totals_by_period ||= {}
    return @income_totals_by_period[key] if @income_totals_by_period.key?(key)
    @income_totals_by_period[key] = build_period_total(classification: "income", period: period, tag_ids: tag_ids)
  end

  def refund_totals(period: Period.current_month, tag_ids: nil)
    key = [ period_cache_key(period), tag_ids ]
    @refund_totals_by_period ||= {}
    return @refund_totals_by_period[key] if @refund_totals_by_period.key?(key)

    scope = family.transactions.refund.visible.excluding_pending.merge(Entry.excluding_scheduled).in_period(period)
    scope = scope.with_any_tag(tag_ids) if tag_ids.present?
    rows = totals_query(transactions_scope: scope, date_range: period.date_range)
      .map { |row| row.with(total: -row.total) }
    @refund_totals_by_period[key] = build_period_total(classification: "expense", period: period, rows: rows)
  end

  # Money moved into investment accounts during the period, for a family that
  # does not count it as spending. Zero for everyone else: their
  # contributions are already part of expense_totals.
  def invested_total(period: Period.current_month)
    total = totals_for_period(period).select { |t| t.classification == "investment" }.sum(&:total)
    Money.new(total, family.currency)
  end

  def net_category_totals(period: Period.current_month)
    key = period_cache_key(period)
    @net_category_totals_by_period ||= {}
    return @net_category_totals_by_period[key] if @net_category_totals_by_period.key?(key)

    expense = expense_totals(period: period)
    income = income_totals(period: period)

    # Use a stable key for each category: id for persisted, invariant token for synthetic
    cat_key = ->(ct) {
      if ct.category.uncategorized?
        :uncategorized
      elsif ct.category.other_investments?
        :other_investments
      else
        ct.category.id
      end
    }

    expense_by_cat = expense.category_totals.reject { |ct| ct.category.subcategory? }.index_by { |ct| cat_key.call(ct) }
    income_by_cat = income.category_totals.reject { |ct| ct.category.subcategory? }.index_by { |ct| cat_key.call(ct) }
    refunds_by_cat = refund_totals(period: period).category_totals.index_by { |ct| cat_key.call(ct) }

    all_keys = (expense_by_cat.keys + income_by_cat.keys).uniq
    raw_expense_categories = []
    raw_income_categories = []

    all_keys.each do |cat|
      exp_ct = expense_by_cat[cat]
      inc_ct = income_by_cat[cat]
      exp_total = exp_ct&.total || 0
      inc_total = inc_ct&.total || 0
      refund = refunds_by_cat[cat]&.total || 0
      legacy_net = exp_total + refund - inc_total
      net_expense = [ legacy_net, 0 ].max - refund
      category = exp_ct&.category || inc_ct&.category

      raw_expense_categories << { category: category, total: net_expense } unless net_expense.zero?
      raw_income_categories << { category: category, total: -legacy_net } if legacy_net.negative?
    end

    total_net_expense = raw_expense_categories.sum { |r| r[:total] }
    total_net_income = raw_income_categories.sum { |r| r[:total] }

    positive_expense = raw_expense_categories.sum { |r| [ r[:total], 0 ].max }
    net_expense_categories = raw_expense_categories.map do |r|
      weight = positive_expense.zero? ? 0 : ([ r[:total], 0 ].max.to_f / positive_expense) * 100
      CategoryTotal.new(category: r[:category], total: r[:total], currency: family.currency, weight: weight)
    end

    net_income_categories = raw_income_categories.map do |r|
      weight = total_net_income.zero? ? 0 : (r[:total].to_f / total_net_income) * 100
      CategoryTotal.new(category: r[:category], total: r[:total], currency: family.currency, weight: weight)
    end

    @net_category_totals_by_period[key] = NetCategoryTotals.new(
      net_expense_categories: net_expense_categories,
      net_income_categories: net_income_categories,
      total_net_expense: total_net_expense,
      total_net_income: total_net_income,
      currency: family.currency
    )
  end

  # Income/expense totals for an arbitrary period, optionally scoped to a
  # subset of accounts (e.g. a dashboard widget's account filter). Unlike
  # `income_totals`/`expense_totals`, this isn't memoized per-period since
  # callers (e.g. a monthly bar chart) typically query several distinct
  # periods and account combinations in one request.
  # Per-day expense totals (in family currency) across a period, powering the
  # dashboard's cumulative spending chart. Same scoping as `expense_totals`.
  # `category_ids` narrows the series to those categories: category ids,
  # plus Category::UNCATEGORIZED_FILTER_VALUE for uncategorized spending. As
  # in the transactions category filter, a parent category also covers its
  # subcategories. nil means every category.
  def daily_expense_series(period:, category_ids: nil)
    return unfiltered_daily_expense_series(period) if category_ids.nil?

    matches = expense_category_matcher(category_ids)
    daily_expense_by_category(period)
      .select { |row| matches.call(row.category_id) }
      .group_by(&:date)
      .map { |date, rows| DailyExpenseTotals::DailyTotal.new(date: date, total: rows.sum { |row| row.total.to_d }) }
  end

  # Categories with spending in the period's daily series, nil standing for
  # uncategorized spending. These are the categories a filter on that series
  # can usefully offer.
  def daily_expense_category_ids(period:)
    daily_expense_by_category(period).map(&:category_id).uniq
  end

  def totals_for(period, account_ids: nil, tag_ids: nil)
    scope = period_transactions(period)
    scope = scope.where(entries: { account_id: account_ids }) if account_ids.present?
    scope = scope.with_any_tag(tag_ids) if tag_ids.present?

    totals(transactions_scope: scope, date_range: period.date_range)
  end

  # Accounts actually reflected in totals/totals_for: visible, not excluded
  # from reports, not tax-advantaged, and (when scoped to a user) included in
  # that user's finances. Callers offering an account filter (e.g. a
  # dashboard widget) should build their options from this, not a broader
  # "accessible accounts" list, or selecting an ineligible account silently
  # computes to zero instead of the totals it actually appears in elsewhere.
  def eligible_accounts
    @eligible_accounts ||= begin
      scope = family.accounts.visible.included_in_reports
      tax_advantaged_ids = family.tax_advantaged_account_ids
      scope = scope.where.not(id: tax_advantaged_ids) if tax_advantaged_ids.present?
      scope = scope.merge(Account.included_in_finances_for(user)) if user
      scope
    end
  end

  # `excluding_kinds` leaves transactions of those kinds out of the monthly
  # totals before the median is taken, and `period` limits the median to the
  # months inside it. Months with no spending are left out either way. Both
  # default to off, so existing callers are unchanged.
  # The retirement plan passes `investment_contribution`: money moved into an
  # investment account is saving, not spending.
  def median_expense(interval: "month", category: nil, excluding_kinds: [], period: nil)
    if category.present?
      raise ArgumentError, "excluding_kinds and period are not supported with a category" if excluding_kinds.any? || period

      category_stats(interval: interval).find { |stat| stat.classification == "expense" && stat.category_id == category.id }&.median || 0
    else
      family_stats(interval: interval, excluding_kinds: excluding_kinds, period: period).find { |stat| stat.classification == "expense" }&.median || 0
    end
  end

  def avg_expense(interval: "month", category: nil)
    if category.present?
      category_stats(interval: interval).find { |stat| stat.classification == "expense" && stat.category_id == category.id }&.avg || 0
    else
      family_stats(interval: interval).find { |stat| stat.classification == "expense" }&.avg || 0
    end
  end

  def median_income(interval: "month", period: nil)
    family_stats(interval: interval, period: period).find { |stat| stat.classification == "income" }&.median || 0
  end

  def reportable_transactions(period:)
    Totals.new(family, transactions_scope: period_transactions(period), date_range: period.date_range,
      included_account_ids:).reportable_transactions
  end

  # The accounts these reports count; nil means every family account.
  def included_account_ids
    @included_account_ids ||= if @accounts
      @accounts.pluck(:id)
    elsif user
      user.finance_accounts.pluck(:id)
    end
  end

  private
    ScopeTotals = Data.define(:transactions_count, :income_money, :expense_money, :invested_money)
    PeriodTotal = Data.define(:classification, :total, :currency, :category_totals)
    CategoryTotal = Data.define(:category, :total, :currency, :weight)
    NetCategoryTotals = Data.define(:net_expense_categories, :net_income_categories, :total_net_expense, :total_net_income, :currency)

    def categories
      # Keep Category#subcategory?'s parent-based orphan semantics without lazy loads.
      @categories ||= family.categories.includes(:parent).to_a
    end

    def period_cache_key(period)
      [ period.start_date, period.end_date ]
    end

    def period_total_cache_key(period, tag_ids)
      [ period_cache_key(period), Array(tag_ids).map(&:to_s).sort ]
    end

    def build_period_total(classification:, period:, rows: nil, tag_ids: nil)
      # Exclude pending transactions from budget calculations
      rows ||= totals_for_period(period, tag_ids: tag_ids)
      totals = rows.select { |t| t.classification == classification }
      classification_total = totals.sum(&:total)

      uncategorized_category = family.categories.uncategorized
      other_investments_category = family.categories.other_investments

      category_totals = [ *categories, uncategorized_category, other_investments_category ].map do |category|
        parent_category_total = if category.uncategorized?
          # Regular uncategorized: NULL category_id and NOT uncategorized investment
          totals.select { |t| t.category_id.nil? && !t.is_uncategorized_investment }&.sum(&:total) || 0
        elsif category.other_investments?
          # Other investments: NULL category_id AND is_uncategorized_investment
          totals.select { |t| t.category_id.nil? && t.is_uncategorized_investment }&.sum(&:total) || 0
        else
          totals.select { |t| t.category_id == category.id }&.sum(&:total) || 0
        end

        children_totals = if category.synthetic?
          0
        else
          totals.select { |t| t.parent_category_id == category.id }&.sum(&:total) || 0
        end

        category_total = parent_category_total + children_totals

        weight = (category_total.zero? || classification_total.zero? ? 0 : category_total.to_f / classification_total) * 100

        CategoryTotal.new(
          category: category,
          total: category_total,
          currency: family.currency,
          weight: weight,
        )
      end

      PeriodTotal.new(
        classification: classification,
        total: category_totals.reject { |ct| ct.category.subcategory? }.sum(&:total),
        currency: family.currency,
        category_totals: category_totals
      )
    end

    def period_transactions(period)
      scope = family.transactions.visible.excluding_pending.merge(Entry.excluding_scheduled)
      start_date = period.start_date
      end_date = period.end_date
      # Linked refunds are reported in their purchase's period (see
      # IncomeStatement::ScopedTransactionsQuery#reported_date_sql), so a
      # refund is included when its purchase falls in the period, and not
      # included just because its own banking date does.
      scope.where(<<~SQL.squish, start_date, end_date, start_date, end_date, start_date, end_date)
        (
          transactions.kind != 'refund' AND entries.date BETWEEN ? AND ?
        ) OR (
          transactions.kind = 'refund' AND transactions.refund_of_id IS NOT NULL AND EXISTS (
            SELECT 1 FROM transactions purchase_transactions
            JOIN entries purchase_entries ON purchase_entries.entryable_id = purchase_transactions.id AND purchase_entries.entryable_type = 'Transaction'
            WHERE purchase_transactions.id = transactions.refund_of_id AND purchase_entries.date BETWEEN ? AND ?
          )
        ) OR (
          transactions.kind = 'refund' AND transactions.refund_of_id IS NULL AND entries.date BETWEEN ? AND ?
        )
      SQL
    end

    def totals_for_period(period, tag_ids: nil)
      @totals_for_period ||= {}
      key = period_total_cache_key(period, tag_ids)
      @totals_for_period[key] ||= begin
        scope = period_transactions(period)
        scope = scope.with_any_tag(tag_ids) if tag_ids.present?
        totals_query(transactions_scope: scope, date_range: period.date_range)
      end
    end

    def unfiltered_daily_expense_series(period)
      Rails.cache.fetch([
        "income_statement", "daily_expense_series", "v2", ExchangeRate::CONVERSION_CACHE_VERSION, family.id, user&.id,
        included_account_ids_hash, period.start_date, period.end_date,
        *cache_freshness_key
      ]) do
        DailyExpenseTotals.new(
          family,
          transactions_scope: period_transactions(period),
          date_range: period.date_range,
          included_account_ids: included_account_ids
        ).call
      end
    end

    # Cached per period and never per filter: every category selection is
    # answered from these rows, so the filter doesn't belong in the key. Rows
    # carry only the category id, not its parent, so moving a subcategory
    # under another parent takes effect without busting the cache.
    def daily_expense_by_category(period)
      @daily_expense_by_category ||= {}
      @daily_expense_by_category[period_cache_key(period)] ||= Rails.cache.fetch([
        "income_statement", "daily_expense_by_category", "v2", ExchangeRate::CONVERSION_CACHE_VERSION, family.id, user&.id,
        included_account_ids_hash, period.start_date, period.end_date,
        *cache_freshness_key
      ]) do
        DailyExpenseTotals.new(
          family,
          transactions_scope: period_transactions(period),
          date_range: period.date_range,
          included_account_ids: included_account_ids,
          by_category: true
        ).call
      end
    end

    # A predicate over a row's category_id for the given selection, expanding
    # each selected parent to its current subcategories (categories nest only
    # one level deep). Memoized per selection, since one request filters
    # several periods the same way.
    def expense_category_matcher(category_ids)
      key = category_ids.map(&:to_s).sort
      (@expense_category_matchers ||= {})[key] ||= begin
        selected = key.to_set
        selected.merge(categories.filter_map { |c| c.id.to_s if selected.include?(c.parent_id.to_s) })

        ->(category_id) { selected.include?(category_id.nil? ? Category::UNCATEGORIZED_FILTER_VALUE : category_id.to_s) }
      end
    end

    def family_stats(interval: "month", excluding_kinds: [], period: nil)
      excluding_kinds = excluding_kinds.map(&:to_s).sort
      date_range = period && [ period.start_date, period.end_date ]
      @family_stats ||= {}
      @family_stats[[ interval, excluding_kinds, date_range ]] ||= Rails.cache.fetch([
        "income_statement", "family_stats", "v2", ExchangeRate::CONVERSION_CACHE_VERSION, family.id, user&.id, interval, included_account_ids_hash, *cache_freshness_key,
        *([ "excluding", *excluding_kinds ] if excluding_kinds.any?),
        *([ "between", *date_range ] if date_range)
      ]) { FamilyStats.new(family, interval:, account_ids: included_account_ids, excluding_kinds:, date_range: period&.date_range).call }
    end

    def category_stats(interval: "month")
      @category_stats ||= {}
      @category_stats[interval] ||= Rails.cache.fetch([
        "income_statement", "category_stats", "v2", CategoryStats::CACHE_VERSION, ExchangeRate::CONVERSION_CACHE_VERSION, family.id, user&.id, interval, included_account_ids_hash, *cache_freshness_key
      ]) { CategoryStats.new(family, interval:, account_ids: included_account_ids).call }
    end

    def included_account_ids_hash
      @included_account_ids_hash ||= included_account_ids ? Digest::MD5.hexdigest(included_account_ids.sort.join(",")) : nil
    end

    # An IncomeStatement is a request-scoped reporting snapshot, like its memoized
    # period totals. Share these aggregate reads across totals and daily series.
    # Rates, target currency, tag membership and whether investing counts as
    # spending can change without touching entries or accounts. Scheduled entries are
    # excluded as of "today", so the key also rolls over daily.
    # Linking or unlinking a payment doesn't touch its entry, so the bill
    # totals' cache key also tracks the allocations and series they read.
    def bill_allocations_version
      @bill_allocations_version ||= begin
        count, allocated_at, series_at = RecurringAllocation.to_family_bills(family).pick(
          Arel.sql("COUNT(*)"),
          Arel.sql("MAX(recurring_allocations.updated_at)"),
          Arel.sql("MAX(recurring_transactions.updated_at)")
        )
        [ count, allocated_at&.to_f, series_at&.to_f ]
      end
    end

    def cache_freshness_key
      @cache_freshness_key ||= [
        Date.current,
        family.entries_cache_version,
        family.tags_version,
        family.accounts_status_version,
        family.currency,
        ExchangeRate.updated_at_version,
        family.investment_contributions_as_spending?
      ]
    end

    # `freshness` adds whatever else the scope reads beyond the entries the
    # default key already tracks.
    def totals_query(transactions_scope:, date_range:, freshness: nil)
      sql_hash = Digest::MD5.hexdigest(transactions_scope.to_sql)

      Rails.cache.fetch([
        "income_statement", "totals_query", Totals::CACHE_VERSION, ExchangeRate::CONVERSION_CACHE_VERSION, family.id, user&.id, included_account_ids_hash, sql_hash, date_range.begin, date_range.end, *cache_freshness_key, *freshness
      ]) { Totals.new(family, transactions_scope: transactions_scope, date_range: date_range, included_account_ids: included_account_ids).call }
    end

    def monthly_totals_query(transactions_scope:, date_range:)
      sql_hash = Digest::MD5.hexdigest(transactions_scope.to_sql)

      Rails.cache.fetch([
        "income_statement", "monthly_totals_query", Totals::CACHE_VERSION, ExchangeRate::CONVERSION_CACHE_VERSION, family.id, user&.id, included_account_ids_hash, sql_hash, date_range.begin, date_range.end, *cache_freshness_key, family.accounts.maximum(:updated_at)&.to_i
      ]) { Totals.new(family, transactions_scope: transactions_scope, date_range: date_range, included_account_ids: included_account_ids, group_by_month: true).call }
    end

    def monetizable_currency
      family.currency
    end
end
