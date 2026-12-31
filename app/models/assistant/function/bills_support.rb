# frozen_string_literal: true

# Shared plumbing for the Bills tools. The Bills pages sit behind a per-family
# feature gate and a per-user account-access scope; tool calls never pass
# through those controllers, so every tool re-checks both here.
#
# Status vocabulary: these tools speak the UI's lifecycle words, not raw
# storage. Nothing in the app writes the stored value "paused" (the Pause
# button stores "inactive"), so "paused" here means the inactive+paused set,
# exactly as the All-bills filter treats it.
module Assistant::Function::BillsSupport
  # Mirrors BillsController::LIFECYCLE_STATUSES with the two review states.
  STATUS_VOCABULARY = {
    "active" => %w[active],
    "suggested" => %w[suggested],
    "paused" => %w[inactive paused],
    "ended" => %w[ended]
  }.freeze

  BANK_REFERENCE_DESCRIPTION = "A stable token from the bank's payment note (Verwendungszweck) for this bill, " \
                               "e.g. a contract or customer number. A payment on the bill's account whose note " \
                               "contains it matches this bill, whatever the amount or date, unless the bill is bound " \
                               "to a merchant and the payment carries a different one. Needs an account; not for " \
                               "income. Use something distinctive, at least 3 characters."

  REFERENCE_ONLY_DESCRIPTION = "With a bank_reference set: match payments by that reference alone and ignore " \
                               "the bill's name and merchant. Default false; has no effect without a reference."

  private
    def recurring_disabled?
      family.recurring_transactions_disabled?
    end

    def recurring_disabled_result
      {
        error: "Bills & recurring transactions are disabled for this family",
        hint: "Do not retry. Tell the user this feature is switched off under Settings -> Recurring transactions, and answer from transaction data instead."
      }
    end

    def accessible_series
      family.recurring_transactions.accessible_by(user)
    end

    def find_series(id)
      unless valid_uuid?(id)
        return [ nil, {
          error: "bill_id is not a valid id",
          hint: "Pass the exact id returned by get_bills."
        } ]
      end

      # find (not find_by): a missing or foreign id raises RecordNotFound,
      # which the tool caller converts into an error+hint result.
      [ accessible_series.find(id), nil ]
    end

    # The write tools' lookup. Reading a shared bill is fine; changing it is
    # not: sharing is per account, so a read-only share must not mutate the
    # series, exactly as RecurringTransactionsController#ensure_series_writable
    # enforces for the pages. Accountless series carry no account gate. The
    # bill is already visible to this user, so naming the reason leaks nothing.
    def find_writable_series(id)
      series, error = find_series(id)
      return [ nil, error ] if error

      if series.account_id.present? && !Account.writable_by(user).where(id: series.account_id).exists?
        return [ nil, {
          error: "#{series.display_name} is on an account shared with you read-only",
          hint: "You can read this bill but not change it. Do not retry."
        } ]
      end

      [ series, nil ]
    end

    def display_status(series)
      case series.status
      when "inactive", "paused" then "paused"
      else series.status
      end
    end

    def serialize_series(series)
      detection = RecurringTransaction::FrequencyPreset.detect(series)

      {
        id: series.id,
        name: series.display_name,
        bill_type: series.bill_type,
        status: display_status(series),
        amount: series.amount_money.abs.format,
        currency: series.currency,
        # The tools' frequency enum is PRESETS; an every-N cadence outside it
        # reads as custom there, as it did before the picker could set one.
        frequency: detection.key.presence_in(RecurringTransaction::FrequencyPreset::PRESETS) || "custom",
        next_due_date: series.next_due_date&.iso8601,
        autopay: series.autopay,
        detected_automatically: !series.manual,
        category: series.category&.name,
        account: account_ref(series.account),
        destination_account: account_ref(series.destination_account),
        monthly_equivalent: series.monthly_equivalent_amount&.abs&.format,
        payment_url: series.payment_url,
        bank_reference: series.bank_reference,
        reference_only: series.reference_only?
      }.compact
    end

    def serialize_occurrence(occurrence)
      return nil if occurrence.nil?

      # Read once, derive locally: resolved_expected_amount is unmemoized and
      # can cost two queries per call under the `last` amount strategy.
      expected = occurrence.resolved_expected_amount
      preload_allocation_sums([ occurrence ]) unless occurrence.instance_variable_defined?(:@cached_confirmed_allocated)
      paid = occurrence.confirmed_allocated

      # Nobody is paying a bill that isn't active, so its leftover reports the
      # pause, not a schedule state that calls it overdue.
      series = occurrence.recurring_transaction
      state = if occurrence.scheduled? && !series.active?
        display_status(series)
      else
        occurrence.derived_state.to_s
      end

      remaining = occurrence.paid? ? 0 : [ expected - paid, 0 ].max
      has_hidden = occurrence.has_hidden_allocations?(accessible_account_ids: accessible_account_ids.to_a)

      {
        due_on: occurrence.due_on.iso8601,
        effective_due_on: occurrence.effective_due_on.iso8601,
        state: state,
        expected: Money.new(expected, occurrence.currency).format,
        paid: (Money.new(paid, occurrence.currency).format unless has_hidden),
        remaining: (Money.new(remaining, occurrence.currency).format unless has_hidden),
        partially_paid: (occurrence.scheduled? && paid.positive? && paid < expected unless has_hidden)
      }
    end

    def account_ref(account)
      return nil if account.nil?

      { id: account.id, name: account.name }
    end

    def accessible_entry?(entry)
      return false if entry.nil?

      accessible_account_ids.include?(entry.account_id)
    end

    def accessible_account_ids
      @accessible_account_ids ||= Account.accessible_by(user).where(family_id: family.id).pluck(:id).to_set
    end

    # One grouped SUM for the given occurrences, injected through the same
    # cache the list views use, so serialization issues no per-row queries.
    def preload_allocation_sums(occurrences)
      rows = occurrences.compact
      return if rows.empty?

      ids = rows.map(&:id)
      sums = visible_confirmed_allocations
                                .where(recurring_occurrence_id: ids)
                                .group(:recurring_occurrence_id)
                                .sum(:allocated_amount)

      hidden_ids = hidden_allocation_occurrence_ids(accessible_account_ids.to_a)
                     .where(recurring_occurrence_id: ids)
                     .pluck(:recurring_occurrence_id)
                     .to_set

      rows.each do |occurrence|
        occurrence.cached_confirmed_allocated = sums[occurrence.id] || 0
        occurrence.cached_has_hidden_allocations = hidden_ids.include?(occurrence.id)
      end
    end

    # Payment-derived amounts and dates on entries the caller cannot read are
    # withheld from tools, even when the bill itself is visible family-wide.
    # If an occurrence has any hidden payment, exclude the whole occurrence from
    # totals to avoid leaking hidden amounts through visible remainders.
    def visible_confirmed_allocations
      account_ids = accessible_account_ids.to_a
      hidden_occurrence_ids = hidden_allocation_occurrence_ids(account_ids)

      visible = RecurringAllocation.confirmed.left_joins(:entry)
      visible = if account_ids.empty?
        visible.where("(recurring_allocations.entry_id IS NULL AND recurring_allocations.source = ?)", "user_created")
      else
        visible.where("(recurring_allocations.entry_id IS NULL AND recurring_allocations.source = ?) OR entries.account_id IN (?)", "user_created", account_ids)
      end
      visible.where.not(recurring_occurrence_id: hidden_occurrence_ids)
    end

    def hidden_allocation_occurrence_ids(account_ids)
      scope = RecurringAllocation.confirmed.left_joins(:entry)
      scope = if account_ids.empty?
        scope.where("recurring_allocations.entry_id IS NOT NULL OR recurring_allocations.source != ?", "user_created")
      else
        scope.where("(recurring_allocations.entry_id IS NOT NULL AND entries.account_id NOT IN (?)) OR (recurring_allocations.entry_id IS NULL AND recurring_allocations.source != ?)", account_ids, "user_created")
      end
      scope.select(:recurring_occurrence_id)
    end

    # current_occurrence resolved from the preloaded association instead of
    # the model's per-series queries (100 series would mean 100 queries).
    def current_occurrence_from_loaded(series)
      occurrences = series.recurring_occurrences.reject(&:historical?)
      occurrences.select(&:scheduled?).min_by(&:due_on) ||
        occurrences.max_by(&:due_on)
    end

    # Spend commitments only: income is not spend and a transfer moves money
    # rather than spending it, so both stay out of any totals row.
    def spend_series?(series)
      !%w[income transfer].include?(series.bill_type)
    end

    # How far a price moved, as a signed percent of what it was. nil when
    # there is no previous amount to compare against.
    def percent_change(previous_amount, new_amount)
      previous = previous_amount.abs
      return nil if previous.zero?

      (((new_amount.abs - previous) / previous) * 100).round(1).to_f
    end
end
