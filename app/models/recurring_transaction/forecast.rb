# Projects a family's active recurring transactions over a date window, filtered
# the way Transaction::Search filters the transactions list, so the Upcoming tab
# and its summary follow the same filter bar as the list.
#
# The window runs from start_date (never before today: past occurrences are
# history, not forecast) to end_date, or DEFAULT_DAYS out when none is given.
# Filters that only describe posted transactions (tags, status, AI, attachment
# and reconcile status) have nothing to match on a series and are reported by
# #ignored_filters instead of being applied.
class RecurringTransaction::Forecast
  DEFAULT_DAYS = 10
  IGNORED_FILTERS = %w[tags status ai_status attachment_status reconcile_status].freeze

  # A series' expected amount: the running average for a manual series that
  # tracks one, otherwise the fixed amount. The type filter uses it; the rest
  # use each occurrence's amount, which defaults to it.
  EXPECTED_AMOUNT_SQL = "(CASE WHEN recurring_transactions.manual AND recurring_transactions.expected_amount_avg IS NOT NULL " \
                        "THEN recurring_transactions.expected_amount_avg ELSE recurring_transactions.amount END)".freeze

  # amount is signed like the series (positive is an expense): the stored
  # occurrence's expected amount when there is one, so a single bill's
  # override shows, filters and totals as it does on the Bills page.
  Occurrence = Data.define(:date, :series, :amount)
  Totals = Data.define(:count, :transfer_count, :income_money, :expense_money, :transfer_inflow_money, :transfer_outflow_money) do
    def +(other)
      with(count: count + other.count, transfer_count: transfer_count + other.transfer_count,
           income_money: income_money + other.income_money, expense_money: expense_money + other.expense_money,
           transfer_inflow_money: transfer_inflow_money + other.transfer_inflow_money,
           transfer_outflow_money: transfer_outflow_money + other.transfer_outflow_money)
    end
  end

  attr_reader :family, :start_date, :end_date

  def initialize(family, user:, filters: {}, cache_version: nil)
    @family = family
    @user = user
    @filters = filters.to_h.with_indifferent_access
    @cache_version = cache_version
    @start_date = [ parse_date(@filters[:start_date]), Date.current ].compact.max
    @end_date = parse_date(@filters[:end_date]) || Date.current + DEFAULT_DAYS
  end

  # Stored occurrences are the schedule: a series forecasts its open ones, on
  # their effective (moved or snoozed) date, so a cycle already paid, skipped
  # or missed is not forecast again. Past the last stored occurrence the
  # schedule continues. A series with nothing stored yet falls back to its
  # cached next_expected_date, as RecurringTransaction#next_due_date does.
  #
  # Each date is one obligation, so two can share a day (a snoozed occurrence
  # landing on the next cycle's date) and dates are not deduplicated.
  #
  # The amount filter applies here rather than in SQL, since an occurrence's
  # own expected amount can differ from its series'.
  def occurrences
    @occurrences ||= begin
      open = open_occurrences.group_by(&:recurring_transaction_id)
      stored_through = stored_horizons
      candidates.flat_map { |series|
        occurrences = if stored_through.key?(series.id)
          stored_occurrences(series, open.fetch(series.id, []), stored_through[series.id])
        else
          hinted_dates(series).map { |date| Occurrence.new(date:, series:, amount: expected_amount(series)) }
        end
        occurrences.select { |occurrence| occurrence.date.between?(start_date, end_date) && amount_matches?(occurrence.amount) }
                   .sort_by(&:date)
      }.sort_by(&:date)
    end
  end

  def series
    occurrences.map(&:series).uniq
  end

  # Transfers count as occurrences and as inflow or outflow, not as income or
  # expense, as in Transaction::Search#totals. Amounts convert to the family
  # currency at the current rate; a currency with no rate is left out rather
  # than counted at 1.
  def totals
    @totals ||= begin
      rates = ExchangeRate.rates_for(occurrences.map { |o| o.series.currency }, to: family.currency)
      sums = Hash.new(0.to_d)

      occurrences.each do |occurrence|
        rate = rates[occurrence.series.currency]
        next if rate.nil?

        amount = occurrence.amount * rate
        prefix = occurrence.series.transfer? ? "transfer_" : ""
        sums[amount.negative? ? "#{prefix}in" : "#{prefix}out"] += amount.abs
      end

      Totals.new(
        count: occurrences.size,
        transfer_count: occurrences.count { |occurrence| occurrence.series.transfer? },
        income_money: Money.new(sums["in"], family.currency),
        expense_money: Money.new(sums["out"], family.currency),
        transfer_inflow_money: Money.new(sums["transfer_in"], family.currency),
        transfer_outflow_money: Money.new(sums["transfer_out"], family.currency)
      )
    end
  end

  # The filtered transactions' totals plus this forecast, for the Upcoming
  # tab's summary.
  def combined_with(actual_totals, actual_count)
    Totals.new(
      count: actual_count, transfer_count: actual_totals.transfer_count,
      income_money: actual_totals.income_money, expense_money: actual_totals.expense_money,
      transfer_inflow_money: actual_totals.transfer_inflow_money, transfer_outflow_money: actual_totals.transfer_outflow_money
    ) + totals
  end

  # Whether the filtered transactions and this forecast are all transfers, so
  # the summary shows Inflow/Outflow. Decided by count as in
  # transactions/_summary, since the sums leave excluded entries out.
  def only_transfers_with?(actual_totals)
    count = actual_totals.count + totals.count
    count.positive? && actual_totals.transfer_count + totals.transfer_count == count
  end

  def ignored_filters
    IGNORED_FILTERS.select { |key| @filters[key].present? }
  end

  private
    attr_reader :user, :filters

    # The active series matching the filters. Only IDs are cached: cached
    # ActiveRecord objects outlive schema changes across upgrades and raise
    # MissingAttributeError for columns added since.
    def candidates
      @candidates ||= begin
        ids = Rails.cache.fetch(cache_key, expires_in: 1.day) { filtered_scope.pluck(:id) }
        ids.empty? ? [] : family.recurring_transactions.where(id: ids)
                                .includes(:recurrence_rules, merchant: { logo_attachment: :blob }).to_a
      end
    end

    # Continuation compares original dates, since stored_through is one: a
    # stored cycle moved off the weekend can be due after it.
    def stored_occurrences(series, open, stored_through)
      beyond = series.schedule.occurrence_pairs_between(start_date, end_date)
                     .select { |pair| pair.original_due_on > stored_through }
      open.map { |stored| Occurrence.new(date: stored.effective_due_on, series:, amount: stored_amount(series, stored)) } +
        beyond.map { |pair| Occurrence.new(date: pair.due_on, series:, amount: expected_amount(series)) }
    end

    # RecurringOccurrence#resolved_expected_amount is unsigned; the series
    # gives the direction.
    def stored_amount(series, stored)
      default = expected_amount(series)
      resolved = stored.resolved_expected_amount(series_amount: default)
      default.negative? ? -resolved : resolved
    end

    def hinted_dates(series)
      hint = series.next_expected_date
      first = hint <= Date.current ? hint : [ hint, series.schedule.next_occurrence_from_today ].compact.min
      [ first ] + series.schedule.occurrences_between(first + 1, end_date)
    end

    def open_occurrences
      return [] if candidates.empty?

      RecurringOccurrence.open_status.where(recurring_transaction_id: candidates.map(&:id))
        .includes(:recurring_transaction)
        .where("GREATEST(due_on, COALESCE(snoozed_until, due_on)) BETWEEN ? AND ?", start_date, end_date).to_a
        .tap { |open| RecurringOccurrence.preload_last_paid_totals(open) }
    end

    # The last stored schedule date of each candidate that has any.
    def stored_horizons
      return {} if candidates.empty?

      RecurringOccurrence.where(recurring_transaction_id: candidates.map(&:id))
        .group(:recurring_transaction_id).maximum(:original_due_on)
    end

    def filtered_scope
      scope = family.recurring_transactions.accessible_by(user).active

      scope = filter_active_accounts(scope)
      scope = filter_accounts(scope)
      scope = filter_categories(scope)
      scope = filter_merchants(scope)
      scope = filter_types(scope)
      filter_search(scope)
    end

    # As in Transaction::Search, the list shows only draft and active accounts
    # unless active_accounts_only is turned off.
    def filter_active_accounts(scope)
      return scope unless ActiveModel::Type::Boolean.new.cast(filters.fetch(:active_accounts_only, true))

      scope.where(account_id: family.accounts.where(status: %w[draft active]).select(:id))
           .or(scope.where(account_id: nil))
    end

    # A transfer shows in the list under both of its accounts, so a series
    # matches on either end.
    def filter_accounts(scope)
      account_ids = []
      account_ids << family.accounts.where(name: filters[:accounts]).pluck(:id) if filters[:accounts].present?
      account_ids << Array(filters[:account_ids]) if filters[:account_ids].present?

      account_ids.reduce(scope) do |filtered, ids|
        filtered.where(account_id: ids).or(filtered.where(destination_account_id: ids))
      end
    end

    # A named category also matches its subcategories, as in the list.
    def filter_categories(scope)
      return scope if filters[:categories].blank?

      names = filters[:categories] - [ Category::UNCATEGORIZED_FILTER_VALUE ]
      named = family.categories.where(name: names)
      ids = named.pluck(:id) + family.categories.where(parent_id: named.select(:id)).pluck(:id)

      if filters[:categories].include?(Category::UNCATEGORIZED_FILTER_VALUE)
        scope.where(category_id: ids).or(scope.where(id: uncategorized_ids(scope)))
      else
        scope.where(category_id: ids)
      end
    end

    # As in Transaction::Search, Uncategorized leaves out the transfers with
    # nothing to categorize (Transaction::UNCATEGORIZED_EXCLUDED_KINDS) but
    # keeps loan payments and investment contributions. A series has no kind
    # of its own, so it gets the one its transfer would be booked as.
    def uncategorized_ids(scope)
      scope.where(category_id: nil).includes(:account, :destination_account).reject { |series|
        series.transfer? && series.account.present? &&
          Transaction::UNCATEGORIZED_EXCLUDED_KINDS.include?(Transfer.kind_for_account(series.destination_account, from_account: series.account))
      }.map(&:id)
    end

    def filter_merchants(scope)
      return scope if filters[:merchants].blank?

      names = filters[:merchants] - [ Merchant::NO_MERCHANT_FILTER_VALUE ]
      named = scope.where(merchant_id: Merchant.where(name: names).select(:id))

      if filters[:merchants].include?(Merchant::NO_MERCHANT_FILTER_VALUE)
        named.or(scope.where(merchant_id: nil))
      else
        named
      end
    end

    # Same buckets as the list: positive amounts are expenses, negative are
    # income, and a series into another account is a transfer.
    def filter_types(scope)
      types = Array(filters[:types]) & %w[income expense transfer]
      return scope if types.empty? || types.size == 3

      conditions = {
        "income" => "#{EXPECTED_AMOUNT_SQL} < 0 AND recurring_transactions.destination_account_id IS NULL",
        "expense" => "#{EXPECTED_AMOUNT_SQL} >= 0 AND recurring_transactions.destination_account_id IS NULL",
        "transfer" => "recurring_transactions.destination_account_id IS NOT NULL"
      }
      scope.where(types.map { |type| "(#{conditions[type]})" }.join(" OR "))
    end

    def filter_search(scope)
      return scope if filters[:search].blank?

      scope.left_joins(:merchant).where(
        "recurring_transactions.name ILIKE :search OR merchants.name ILIKE :search",
        search: "%#{ActiveRecord::Base.sanitize_sql_like(filters[:search])}%"
      )
    end

    def amount_matches?(amount)
      return true if filters[:amount].blank?

      target = filters[:amount].to_d.abs
      case filters[:amount_operator]
      when "equal" then (amount.abs - target).abs <= 0.01
      when "less" then amount.abs < target
      when "greater" then amount.abs > target
      else true
      end
    end

    def expected_amount(series)
      series.manual? && series.expected_amount_avg.present? ? series.expected_amount_avg : series.amount
    end

    # Which series match does not depend on the window, so it is not in the key.
    def cache_key
      applied = filters.except(*IGNORED_FILTERS, :start_date, :end_date, :amount, :amount_operator).sort.to_h
      [
        "transactions_projected_recurring/v9", family.id, user.id, Date.current,
        Digest::SHA256.hexdigest(applied.to_json), @cache_version
      ].join("/")
    end

    def parse_date(value)
      Date.iso8601(value.to_s) if value.present?
    rescue Date::Error
      nil
    end
end
