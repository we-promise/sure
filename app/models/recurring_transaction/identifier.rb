class RecurringTransaction
  # Bills subsystem: detection now clusters amounts within a tolerance rather
  # than requiring an exact match, claims existing series instead of duplicating
  # them, lands unclaimed patterns as `suggested`, and offers candidate patterns
  # to the add-bill pickers.
  class Identifier
    # Ids of the series the last identify_recurring_patterns run attributed
    # ordinary charges to, by claiming or creating them.
    attr_reader :family, :claimed_series_ids

    def initialize(family)
      @family = family
      @claimed_series_ids = []
    end

    # Amounts within this percentage of a cluster's running mean belong to the
    # same obligation, so a price creep stays one series instead of forking a
    # new row per price. Mirrors the recurring_transactions.amount_tolerance_pct
    # column default.
    DEFAULT_TOLERANCE_PCT = 7.5

    # Sub-dollar patterns (penny vault transfers, rounding sweeps) are never
    # worth offering as a bill or income starting point.
    MINIMUM_CANDIDATE_AMOUNT = 1

    # Accounts whose activity is never a bill or an income source. Brokerage and
    # retirement feeds deliver dividends, reinvestments and payroll
    # contributions as plain Transaction rows rather than Trades, on a fixed
    # monthly cadence and in tightly clustered amounts -- the exact shape the
    # detector looks for. Left in, a fund's monthly dividend is offered as a
    # subscription, and a 401k contribution is detected as recurring INCOME
    # because it is an inflow to the account, which inflates cash-flow
    # projections. Trades are already skipped via the entryable_type filter;
    # this covers the same activity when a provider reports it as a transaction.
    #
    # accountable_type is nullable, and SQL NOT IN never matches NULL, so the
    # predicates below admit NULL explicitly rather than silently dropping
    # entries from an account whose type was never set.
    NON_BILLABLE_ACCOUNTABLE_TYPES = %w[Investment Crypto].freeze

    # Read-only: recurring-shaped patterns NOT already covered by an
    # existing series, for the add-dialog picker. Two consistent
    # occurrences are enough to OFFER a candidate (the automatic pipeline
    # keeps requiring three to act on its own).
    def candidate_patterns(sign: :outflow, min_occurrences: 2)
      wanted_negative = sign == :inflow
      existing_by_identity = saved_series_by_identity
      patterns = collect_patterns(min_occurrences: min_occurrences)

      claim_patterns(patterns, existing_by_identity, min_occurrences: min_occurrences).filter_map do |pattern, claimed|
        next if claimed
        next unless pattern[:amount].negative? == wanted_negative
        next if pattern[:expected_amount_avg].abs < MINIMUM_CANDIDATE_AMOUNT

        pattern
      end
    end

    # Income candidates are source-based, not amount-clustered: a variable
    # paycheck (weekly hours) never forms an amount cluster and rarely
    # lands on the same day of the month, but several deposits from one
    # source inside the lookback is exactly what a payday source looks
    # like. Bills keep the stricter pattern shape via candidate_patterns.
    def income_source_candidates(lookback: 90.days, min_occurrences: 2)
      declared_income = family.recurring_transactions.where(bill_type: "income").to_a

      inflows = family.entries
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
        .where(entryable_type: "Transaction")
        .where("accounts.accountable_type IS NULL OR accounts.accountable_type NOT IN (?)", NON_BILLABLE_ACCOUNTABLE_TYPES)
        .where("entries.date >= ?", lookback.ago.to_date)
        .where("entries.amount < 0")
        .where.not("transactions.kind": Transaction::TRANSFER_KINDS)
        .includes(:entryable)
        .to_a

      inflows
        .group_by do |entry|
          transaction = entry.entryable
          identifier = transaction.merchant_id.present? ? [ :merchant, transaction.merchant_id ] : [ :name, entry.name ]
          [ identifier, entry.currency, entry.account_id ]
        end
        .filter_map do |(identifier, currency, account_id), group|
          next if group.size < min_occurrences

          amounts = group.map { |entry| entry.amount.abs }
          next if (amounts.sum / amounts.size) < MINIMUM_CANDIDATE_AMOUNT
          next if claimed_income_source?(declared_income, identifier, currency, account_id)

          last_occurrence = group.max_by(&:date)

          {
            name: identifier.first == :name ? identifier.last : nil,
            merchant_id: identifier.first == :merchant ? identifier.last : nil,
            currency: currency,
            account_id: account_id,
            amount: last_occurrence.amount,
            expected_amount_avg: -(amounts.sum / amounts.size),
            last_occurrence_date: last_occurrence.date,
            occurrence_count: group.size,
            entries: group
          }
        end
        .sort_by { |candidate| -candidate[:entries].sum { |entry| entry.amount.abs } }
    end

    # Identify and create/update recurring transactions for the family
    def identify_recurring_patterns
      claimed_series_ids.clear
      three_months_ago = 3.months.ago.to_date
      recurring_patterns = collect_patterns(min_occurrences: 3)

      # Claim-or-create. Existing rows are grouped by identity (merchant or
      # name, currency, account) and each pattern claims the nearest existing
      # series whose amount sits within tolerance -- INCLUDING manual and
      # ended rows, so detection can never recreate a bill the user already
      # declared by hand or dismissed. Only an unclaimed pattern creates a
      # row, and it lands as `suggested`, awaiting confirmation.
      existing_by_identity = saved_series_by_identity

      claimed_patterns, unclaimed_patterns =
        claim_patterns(recurring_patterns, existing_by_identity, min_occurrences: 3).partition { |_pattern, claimed| claimed }

      refresh_claimed_series(claimed_patterns)

      unclaimed_patterns.each do |pattern, _claimed|
        identity = pattern_identity(pattern)
        candidates = existing_by_identity[identity] || []

        # A series created earlier in this loop can cover this pattern too.
        claimed = nearest_within_tolerance(candidates, pattern[:expected_amount_avg])

        if claimed
          update_claimed_series(claimed, pattern) if refreshable?(claimed)
          next
        end

        begin
          created = create_suggested_series(pattern, scoped: candidates.any?)
          claimed_series_ids << created.id
          (existing_by_identity[identity] ||= []) << created
        rescue ActiveRecord::RecordNotUnique
          # Race: another process created the same identity between load and
          # save. Re-read and treat it as the claimed series.
          racer = family.recurring_transactions.find_by(identity_conditions(pattern, scoped: candidates.any?))
          next unless racer && refreshable?(racer)

          claimed_series_ids << racer.id
          update_claimed_series(racer, pattern)
        end
      end

      # Also check for manual recurring transactions that might need variance updates
      update_manual_recurring_transactions(three_months_ago)

      recurring_patterns.size
    end

    # Update variance for existing manual recurring transactions.
    #
    # Transfer rows (destination_account_id present) are skipped: their
    # variance / occurrence tracking would need pair-detection across
    # both endpoints rather than the single-account name/merchant match
    # the helper performs. Issue #1590 tracks the proper Cleaner-aware
    # matching for recurring transfers.
    def update_manual_recurring_transactions(_since_date)
      manual_recurring_transactions = family.recurring_transactions
        .where(manual: true, status: "active", destination_account_id: nil)
        .includes(:account)
        .to_a

      matching_entries_by_recurring_id = matching_entries_by_manual_recurring_id(
        manual_recurring_transactions,
        lookback_months: 6
      )

      manual_recurring_transactions.each do |recurring|
        matching_entries = matching_entries_by_recurring_id.fetch(recurring.id, [])
        next if matching_entries.empty?

        # Extract amounts and dates from all matching entries
        matching_amounts = matching_entries.map(&:amount)
        last_entry = matching_entries.max_by(&:date)

        # Recalculate variance from all occurrences (including identical amounts)
        # The series' own schedule computes the next date so a manual row
        # with weekly or other non-monthly rules advances on its real
        # cadence; legacy monthly rows keep byte-identical behavior.
        recurring.update!(
          expected_amount_min: matching_amounts.min,
          expected_amount_max: matching_amounts.max,
          expected_amount_avg: matching_amounts.sum / matching_amounts.size,
          occurrence_count: matching_amounts.size,
          last_occurrence_date: last_entry.date,
          next_expected_date: recurring.schedule.next_occurrence_after(last_entry.date)
        )

        fill_blank_category(recurring, modal_category_id(matching_entries))
      end
    end

    private
      # The add-bill form builds a blank bill on the family before asking for
      # candidates, and that one must not take part in claiming.
      def saved_series_by_identity
        family.recurring_transactions.select(&:persisted?).group_by { |recurring| identity_key(recurring) }
      end

      # Identity as the unique indexes see it, minus dedup_scope: several
      # series can legitimately share this key (subscription tiers), which is
      # exactly why claiming goes through amount-nearness rather than lookup.
      def identity_key(recurring)
        identifier = recurring.merchant_id.present? ? [ :merchant, recurring.merchant_id ] : [ :name, recurring.matcher_name ]
        [ identifier, recurring.currency, recurring.account_id, recurring.destination_account_id ]
      end

      # Shared pattern collection: groups three months of non-transfer
      # entries by identity, clusters amounts within tolerance, and keeps
      # clusters that recur on a consistent day. The caller decides how many
      # occurrences constitute a pattern.
      def collect_patterns(min_occurrences:)
        three_months_ago = 3.months.ago.to_date

        # Skip transfer-kind transactions: they're one half of a Transfer pair, so grouping them
        # under their single account would produce incoherent recurring "patterns" that don't
        # represent the underlying account-pair flow. Recurring transfers are tracked on a
        # different shape (RecurringTransaction with destination_account_id). Filtering at the
        # SQL level avoids loading and discarding transfer entries for a busy family.
        entries_with_transactions = family.entries
          .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id")
          .where(entryable_type: "Transaction")
          .where("accounts.accountable_type IS NULL OR accounts.accountable_type NOT IN (?)", NON_BILLABLE_ACCOUNTABLE_TYPES)
          .where("entries.date >= ?", three_months_ago)
          .where.not("transactions.kind": Transaction::TRANSFER_KINDS)
          .includes(entryable: :merchant)
          .to_a

        # Group by merchant (if present) or name, plus currency and account --
        # deliberately NOT by amount. Amounts are clustered within tolerance
        # inside each group, so three subscription tiers to one merchant remain
        # three patterns while a price creep stays one.
        grouped_transactions = entries_with_transactions
          .select { |entry| entry.entryable.is_a?(Transaction) }
          .group_by do |entry|
            transaction = entry.entryable
            identifier = transaction.merchant_id.present? ? [ :merchant, transaction.merchant_id ] : [ :name, entry.name ]
            [ identifier, entry.currency, entry.account_id ]
          end

        patterns = []

        grouped_transactions.each do |(identifier, currency, account_id), entries|
          cluster_by_amount(entries).each do |cluster|
            pattern = build_pattern(cluster, identifier, currency, account_id, min_occurrences: min_occurrences)
            patterns << pattern if pattern
          end
        end

        patterns
      end

      # The pattern these entries form, or nil when they are too few, too old
      # or too scattered across the month to be one.
      def build_pattern(entries, identifier, currency, account_id, min_occurrences:)
        return if entries.size < min_occurrences

        # Check if the last occurrence was within the last 45 days
        last_occurrence = entries.max_by(&:date)
        return if last_occurrence.date < 45.days.ago.to_date

        # Check if transactions occur on similar days (within 5 days of each other)
        days_of_month = entries.map { |e| e.date.day }.sort
        return unless days_cluster_together?(days_of_month)

        amounts = entries.map(&:amount)
        identifier_type, identifier_value = identifier

        pattern = {
          # The most recent charge is the current price; the cluster's
          # spread is recorded as the variance band.
          amount: last_occurrence.amount,
          expected_amount_min: amounts.min,
          expected_amount_max: amounts.max,
          expected_amount_avg: amounts.sum / amounts.size,
          currency: currency,
          account_id: account_id,
          expected_day_of_month: calculate_expected_day(days_of_month),
          last_occurrence_date: last_occurrence.date,
          occurrence_count: entries.size,
          entries: entries
        }

        if identifier_type == :merchant
          pattern[:merchant_id] = identifier_value
        else
          pattern[:name] = identifier_value
        end

        pattern
      end

      # Splits a group's entries into amount clusters: sorted by amount, an
      # entry joins the current cluster while it sits within tolerance of the
      # cluster's running mean, else starts a new one. Comparing against the
      # mean (not the neighbor) stops a chain of small steps from drifting one
      # cluster across genuinely different prices.
      def cluster_by_amount(entries)
        clusters = []

        entries.sort_by(&:amount).each do |entry|
          current = clusters.last

          if current && within_tolerance?(cluster_mean(current), entry.amount)
            current << entry
          else
            clusters << [ entry ]
          end
        end

        clusters
      end

      def cluster_mean(cluster)
        cluster.sum(&:amount) / cluster.size
      end

      def within_tolerance?(reference, amount)
        (amount - reference).abs <= reference.abs * (DEFAULT_TOLERANCE_PCT / 100.0)
      end

      # A payday source is claimed by ANY declared income series sharing its
      # identity, regardless of amount: variable pay means amount-nearness is
      # meaningless for income.
      def claimed_income_source?(declared_income, identifier, currency, account_id)
        identifier_type, identifier_value = identifier

        declared_income.any? do |recurring|
          next false unless recurring.currency == currency
          next false if recurring.account_id.present? && recurring.account_id != account_id

          if identifier_type == :merchant
            recurring.merchant_id == identifier_value
          else
            recurring.merchant_id.nil? && recurring.matcher_name == identifier_value
          end
        end
      end

      # Pairs each pattern with the existing series that covers it, or nil. A
      # series sharing the pattern's identity covers all of it. Failing that, a
      # series without a merchant covers the charges the matcher would pay it
      # with, and what is left has to form a pattern of its own: one merchant's
      # charges can carry several bank texts, only some of which a bill knows.
      # A suggestion may have been made for just that remainder, so it does not
      # take the whole pattern while a bill covers part of it.
      def claim_patterns(patterns, existing_by_identity, min_occurrences:)
        # A note naming one active bill's reference rules out the others, as in
        # the matcher.
        referenced = existing_by_identity.values.flatten.select do |recurring|
          recurring.active? && recurring.bank_reference.present? && recurring.reference_effective?
        end

        patterns.flat_map do |pattern|
          identity = pattern_identity(pattern)
          own_series = existing_by_identity[identity] || []
          same_identity = nearest_within_tolerance(own_series, pattern[:expected_amount_avg])
          next [ [ pattern, same_identity ] ] if same_identity && !same_identity.suggested?

          identifier, currency, account_id, _destination = identity
          # A series without an account takes charges from any of them.
          scopes = [ [ currency, account_id, nil ], [ currency, nil, nil ] ]
          name_keyed = existing_by_identity.flat_map do |(other_identifier, *other_scope), series|
            other_identifier.first == :name && scopes.include?(other_scope) ? series : []
          end
          # What no other series covers is the suggestion's, whatever its band.
          name_keyed -= own_series if same_identity

          parts = pattern[:entries].group_by { |entry| nearest_payable_series(entry, name_keyed, referenced) }.filter_map do |series, entries|
            part = build_pattern(entries, identifier, currency, account_id, min_occurrences: min_occurrences)
            [ part, series || nearest_within_tolerance(own_series, part[:expected_amount_avg]) ] if part
          end

          same_identity && parts.empty? ? [ [ pattern, same_identity ] ] : parts
        end
      end

      def nearest_payable_series(entry, series, referenced)
        named_in_note = referenced.select do |recurring|
          recurring.account_id == entry.account_id && recurring.note_carries_reference?(entry.notes)
        end

        series
          .select { |recurring| named_in_note.empty? || named_in_note.include?(recurring) || recurring.typed_income? }
          .select { |recurring| payable_with?(recurring, entry) }
          .min_by { |recurring| (recurring.amount - entry.amount).abs }
      end

      # The matcher's own rules for a series without a merchant: the amount
      # inside its effective tolerance, and its reference in the note or, unless
      # it matches by reference only, a name it knows.
      def payable_with?(recurring, entry)
        band = recurring.amount.abs * recurring.effective_amount_tolerance_pct / 100
        return false if (entry.amount - recurring.amount).abs > band
        return true if recurring.reference_effective? && recurring.note_carries_reference?(entry.notes)

        !recurring.reference_only? && recurring.named_on?(entry)
      end

      def nearest_within_tolerance(candidates, target_amount)
        candidates
          .select { |recurring| within_tolerance?(target_amount, recurring.amount) }
          .min_by { |recurring| (recurring.amount - target_amount).abs }
      end

      # Manual rows are refreshed by the dedicated variance pass; ended rows are
      # tombstones (the user dismissed or cancelled the bill). A reference-only
      # series is tracked by its note alone, not by the name or merchant groups
      # this pass refreshes it from. A series without an account is visible to
      # the whole family, so it must not record the charges of one account.
      def refreshable?(recurring)
        !(recurring.manual? || recurring.ended? || recurring.reference_only? || recurring.account_id.nil?)
      end

      # Refreshes each series once, whatever order its patterns came in. Its own
      # identity decides the schedule; without one, the pattern charged last.
      def refresh_claimed_series(claimed_patterns)
        claimed_series_ids.concat(claimed_patterns.map { |_pattern, series| series.id }.uniq)
        to_refresh = claimed_patterns.group_by(&:last).select { |series, _pairs| refreshable?(series) }
        preload_series_to_refresh(to_refresh.keys)

        to_refresh.each do |series, pairs|
          pattern = pairs.map(&:first).max_by do |candidate|
            own = pattern_identity(candidate) == identity_key(series)
            [ own ? 1 : 0, candidate[:last_occurrence_date], candidate[:occurrence_count] ]
          end

          update_claimed_series(series, pattern)
        end
      end

      # update_claimed_series reads each series' recurrence_rules
      # (sync_monthly_rule_day, Schedule.for) and accounts
      # (accounts_belong_to_family on update!). Batch-load them for only the
      # series this run will refresh -- not the manual/ended tombstones or
      # unmatched rows that stay in existing_by_identity purely for claiming.
      # Read-only and best-effort: a series missed here just loads lazily.
      def preload_series_to_refresh(series)
        return if series.empty?

        ActiveRecord::Associations::Preloader.new(
          records: series,
          associations: [ :recurrence_rules, :account, :destination_account ]
        ).call
      end

      # Same shape as identity_key, built from a detected pattern.
      def pattern_identity(pattern)
        [ pattern[:merchant_id] ? [ :merchant, pattern[:merchant_id] ] : [ :name, pattern[:name] ],
          pattern[:currency], pattern[:account_id], nil ]
      end

      # Refreshes a claimed series' cadence bookkeeping and variance band.
      # Amount and status are left alone (price changes belong to
      # PriceChangeDetector), and so is the due day once the user has pinned
      # the schedule.
      def update_claimed_series(recurring, pattern)
        # A detected day shift lands before the date math, so the persisted
        # next_expected_date agrees with the regenerated occurrences instead
        # of keeping the old day for a cycle.
        recurring.last_occurrence_date = pattern[:last_occurrence_date]
        unless recurring.schedule_pinned?
          recurring.expected_day_of_month = pattern[:expected_day_of_month]
          sync_monthly_rule_day(recurring, pattern[:expected_day_of_month])
        end

        recurring.update!(
          last_occurrence_date: pattern[:last_occurrence_date],
          next_expected_date: recurring.schedule.next_occurrence_after(pattern[:last_occurrence_date]),
          occurrence_count: pattern[:occurrence_count],
          expected_amount_min: pattern[:expected_amount_min],
          expected_amount_max: pattern[:expected_amount_max],
          expected_amount_avg: pattern[:expected_amount_avg]
        )

        if fillable_category?(recurring)
          classification = Classifier.classify(name: pattern[:name] || pattern[:entries].first.name, entries: pattern[:entries])
          fill_blank_category(recurring, classification.category_id)
        end
      end

      # A series' category is classified once, when detection creates it, so
      # transactions categorised afterwards never reached it. Fill a blank one
      # from what its transactions now carry; a category already on the series
      # (the user's, or an earlier fill) is never overwritten, and income stays
      # uncategorised as it is at creation.
      #
      # The series was loaded at the start of the run, so a category the user
      # saved since is not on this copy. The blank check is therefore repeated
      # in the UPDATE itself, against the row as it stands, and the write
      # touches nothing else. It runs after the bookkeeping update! so that
      # save never carries a category of its own.
      #
      # update_all also skips category_belongs_to_family, and a transaction's
      # category_id carries no ownership check of its own, so the id is
      # checked against the family here.
      def fill_blank_category(recurring, category_id)
        return if category_id.blank? || !fillable_category?(recurring)
        return unless family.categories.exists?(id: category_id)

        filled = RecurringTransaction
          .where(id: recurring.id, category_id: nil)
          .update_all(category_id: category_id, updated_at: Time.current)
        return unless filled == 1

        recurring.category_id = category_id
        recurring.clear_attribute_changes([ :category_id ])
      end

      def fillable_category?(recurring)
        recurring.category_id.blank? && !recurring.typed_income?
      end

      # The manual pass loads entries without their transactions, so the
      # category rides along as a selected column. Ties and the "most common"
      # rule match Classifier#modal_category_id.
      def modal_category_id(entries)
        entries.filter_map { |entry| entry.read_attribute("transaction_category_id") }
               .tally
               .max_by { |_category_id, count| count }
               &.first
      end

      # Scheduling reads recurrence_rules, not expected_day_of_month, so a
      # detected day shift must move the rule and regenerate future occurrences.
      def sync_monthly_rule_day(recurring, day)
        rules = recurring.recurrence_rules
        return unless rules.size == 1

        rule = rules.first
        return unless rule.frequency == "monthly" && rule.interval == 1
        return if rule.day_of_month.blank? || rule.day_of_month == RecurrenceRule::LAST
        return if rule.day_of_month == day

        rule.update!(day_of_month: day)
        # When the day column itself is about to change, the model's own
        # after_commit regenerates once on save. The explicit pass is only
        # for a rule that drifted out of agreement with an unchanged column.
        OccurrenceGenerator.new(recurring).regenerate_future! unless recurring.will_save_change_to_expected_day_of_month?
      end

      def create_suggested_series(pattern, scoped:)
        account = pattern[:account_id] && Account.find_by(id: pattern[:account_id])
        classification = Classifier.classify(
          name: pattern[:name] || pattern[:entries].first.name,
          entries: pattern[:entries],
          account: account
        )
        income = pattern[:amount].negative?

        family.recurring_transactions.create!(
          identity_conditions(pattern, scoped: scoped).merge(
            amount: pattern[:amount],
            expected_amount_min: pattern[:expected_amount_min],
            expected_amount_max: pattern[:expected_amount_max],
            expected_amount_avg: pattern[:expected_amount_avg],
            expected_day_of_month: pattern[:expected_day_of_month],
            last_occurrence_date: pattern[:last_occurrence_date],
            next_expected_date: calculate_next_expected_date(pattern[:last_occurrence_date], pattern[:expected_day_of_month]),
            occurrence_count: pattern[:occurrence_count],
            status: "suggested",
            bill_type: income ? "income" : classification.bill_type,
            category_id: income ? nil : classification.category_id,
            autopay: income ? false : classification.autopay,
            manual: false,
        matcher_hints: pattern[:name] ? { "detected_name" => pattern[:name] } : {}
          )
        )
      end

      # A second series for an already-taken identity is distinguished by
      # stamping the cluster's mean amount into dedup_scope.
      def identity_conditions(pattern, scoped:)
        {
          currency: pattern[:currency],
          account_id: pattern[:account_id],
          merchant_id: pattern[:merchant_id],
          name: pattern[:merchant_id].present? ? nil : pattern[:name],
          dedup_scope: scoped ? pattern[:expected_amount_avg].round(2).to_s("F") : ""
        }
      end

      def matching_entries_by_manual_recurring_id(recurring_transactions, lookback_months:)
        return {} if recurring_transactions.empty?

        lookback_date = lookback_months.months.ago.to_date
        currencies = recurring_transactions.map(&:currency).uniq
        account_ids = recurring_transactions.filter_map(&:account_id).uniq

        entries = family.entries
          .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
          .where(entries: { entryable_type: "Transaction", currency: currencies })
          .where("entries.date >= ?", lookback_date)
          .select("entries.*, transactions.merchant_id AS transaction_merchant_id, transactions.category_id AS transaction_category_id")
          .order(date: :desc)

        # Legacy manual rows without account_id can match any account in the
        # family, so only push account filtering into SQL when every row is
        # account-scoped.
        if account_ids.any? && recurring_transactions.all? { |recurring| recurring.account_id.present? }
          entries = entries.where(entries: { account_id: account_ids })
        end

        candidate_entries = entries.to_a

        recurring_transactions.to_h do |recurring|
          [
            recurring.id,
            candidate_entries.select { |entry| manual_recurring_matches_entry?(recurring, entry) }
          ]
        end
      end

      def manual_recurring_matches_entry?(recurring, entry)
        # Identified by its note alone; the matcher tracks it, not name and day.
        return false if recurring.reference_only?
        return false unless entry.currency == recurring.currency
        return false if recurring.account_id.present? && entry.account_id != recurring.account_id
        # Anchor on the row's stable, user-set seed amount (not
        # expected_amount_avg, which the very corruption we're guarding
        # against here could already have skewed) so unrelated charges that
        # happen to share a merchant/day don't get averaged in (issue #2936
        # follow-up).
        return false unless RecurringTransaction.amount_within_variance_band?(entry.amount, recurring.amount)
        return false unless recurring.schedule.matches_day?(entry.date)

        if recurring.merchant_id.present?
          entry.read_attribute("transaction_merchant_id") == recurring.merchant_id
        else
          entry.name == recurring.matcher_name
        end
      end

      # A recurring charge lands on the SAME day each month: every occurrence
      # must sit within the matching tolerance (2 days) of the expected day
      # on the circular calendar. Circular distance is what handles short
      # months -- a day-30 bill's February charge on the 28th is 2 away, in.
      #
      # This replaced a standard-deviation test that averaged the drift and
      # so accepted charges scattered across the 5th, 10th and 15th as one
      # "recurring" pattern. Consistency is per-occurrence, not on average,
      # and detection now agrees with the matcher about what "the same
      # occurrence" means.
      def days_cluster_together?(days)
        return false if days.empty?

        expected = calculate_expected_day(days)

        days.all? { |day| circular_distance(day, expected) <= Schedule::DAY_MATCH_TOLERANCE }
      end

      # Circular day distance is owned by Schedule; kept as a private alias
      # for the clustering math above.
      def circular_distance(day1, day2)
        Schedule.circular_day_distance(day1, day2)
      end

      # Calculate the expected day based on the most common day
      # Uses circular rotation to handle month-wrapping sequences (e.g., [29, 30, 31, 1, 2])
      def calculate_expected_day(days)
        return days.first if days.size == 1

        # Convert to 0-indexed (0-30 instead of 1-31) for modular arithmetic
        days_0 = days.map { |d| d - 1 }

        # Find the rotation (pivot) that minimizes span, making the cluster contiguous
        # This handles month-wrapping sequences like [29, 30, 31, 1, 2]
        best_pivot = 0
        min_span = Float::INFINITY

        (0..30).each do |pivot|
          rotated = days_0.map { |d| (d - pivot) % 31 }
          span = rotated.max - rotated.min

          if span < min_span
            min_span = span
            best_pivot = pivot
          end
        end

        # Rotate days using best pivot to create contiguous array
        rotated_days = days_0.map { |d| (d - best_pivot) % 31 }.sort

        # Calculate median on rotated, contiguous array
        mid = rotated_days.size / 2
        rotated_median = if rotated_days.size.odd?
          rotated_days[mid]
        else
          # For even count, average and round
          ((rotated_days[mid - 1] + rotated_days[mid]) / 2.0).round
        end

        # Map median back to original day space (unrotate) and convert to 1-indexed
        original_day = (rotated_median + best_pivot) % 31 + 1

        original_day
      end

      # Calculate next expected date. Date math is owned by Schedule.
      def calculate_next_expected_date(last_date, expected_day)
        Schedule.new(expected_day_of_month: expected_day).next_occurrence_after(last_date)
      end
  end
end
