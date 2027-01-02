class Loan < ApplicationRecord
  include Accountable

  SUBTYPES = {
    "mortgage" => { short: "Mortgage", long: "Mortgage" },
    "student" => { short: "Student Loan", long: "Student Loan" },
    "auto" => { short: "Auto Loan", long: "Auto Loan" },
    "home_equity" => { short: "Home Equity", long: "Home Equity Loan" },
    "line_of_credit" => { short: "Line of Credit", long: "Line of Credit" },
    "business" => { short: "Business Loan", long: "Business Loan" },
    "other" => { short: "Other Loan", long: "Other Loan" }
  }.freeze

  # The rate types the form offers. They are not the only ones a loan can
  # carry: PlaidAccount::Liabilities::MortgageProcessor writes Plaid's raw
  # `interest_rate.type` straight through ("arm", among others), and a loan
  # whose rate can move is variable whatever the provider's word for it.
  # So the predicates below read the column as: "fixed" is fixed, any other
  # non-blank value is variable, and blank says nothing -- such a loan is
  # not amortizable and gets what it got before schedules existed: no
  # schedule, no tab. VARIABLE_RATE_TYPES is the form's vocabulary only,
  # for the rate-change editor to know which of its options to open for.
  FIXED_RATE_TYPE = "fixed".freeze
  VARIABLE_RATE_TYPES = %w[variable adjustable].freeze

  # An annual percentage, matching the bound the rate-change input declares.
  MAX_INTEREST_RATE = 100

  # The end of the fixed period in force and the balance projected for it.
  TermEnd = Data.define(:date, :balance)

  # Recorded changes to the contract. Saved with the loan and validated by
  # #term_changes_must_be_valid, which reports a row's error as the loan's own
  # so the account form can show it.
  has_many :term_changes, class_name: "Loan::TermChange", inverse_of: :loan,
           dependent: :delete_all, autosave: true, validate: false

  validates :subtype, inclusion: { in: SUBTYPES.keys }, allow_blank: true
  # The form caps the date picker at today; this is the same bound where a
  # crafted request cannot skip it. A loan drawn down in the future has no
  # history to chart and would schedule a first payment months away while
  # charging a month's interest for the gap.
  validates :start_date, comparison: { less_than_or_equal_to: -> { Date.current } }, allow_nil: true

  # What the borrower put in up front. Not part of the amortisation -- the loan
  # amortises what was actually lent -- but it is what makes leverage readable:
  # a 20,000 deposit against an 80,000 loan is a different position from the
  # same loan against 5,000.
  validates :down_payment, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  validates :insurance_rate, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  # The form's "None" option submits an empty string, which means no type
  # recorded (read as decreasing). Stored as NULL: the column's check
  # constraint admits NULL but not '', so allowing blank here would only move
  # the rejection from a validation error to a database error.
  normalizes :insurance_rate_type, with: ->(value) { value.presence }
  validates :insurance_rate_type, inclusion: { in: Loan::Insurance::RATE_TYPES }, allow_nil: true

  # How much was borrowed for every unit the borrower put in. Nil without a
  # down payment recorded: a loan with no deposit is not infinitely leveraged,
  # it is a loan whose leverage nobody has told us.
  LEVERAGE_BANDS = {
    conservative: 0..4,
    moderate: 4..8,
    high: 8..
  }.freeze

  # The contracted repayment, for a loan that has exactly one.
  #
  # Deliberately still nil for a variable loan even though it now has a
  # schedule: such a loan does not HAVE a single monthly payment, and quoting
  # the one it opened with would be a stale figure presented as a current one.
  # Answering it properly means re-amortising today's balance at today's rate,
  # which needs the projection this engine does not yet carry.
  def monthly_payment
    return nil if term_months.nil? || interest_rate.nil? || rate_type.nil? || rate_type != FIXED_RATE_TYPE
    # A recorded term change gives a fixed loan more than one repayment too.
    return nil if term_changes?
    # Non-positive, not just zero: `amortizable?` rejects both, so anything that
    # slips past here would fall through to a nil schedule instead of a payment.
    return Money.new(0, account.currency) if original_balance.amount <= 0 || term_months <= 0

    amortization_schedule&.periodic_payment
  end

  # A loan can be amortised once we know what was borrowed, at what rate, and
  # over how long.
  #
  # Variable loans are included. They were excluded while a schedule could only
  # be built off a single rate -- "a schedule built off today's rate would be
  # fiction" -- but the schedule now re-amortises at each recorded rate change,
  # so the objection no longer holds. A variable loan with no changes recorded
  # yet simply runs at its base rate, which is what it is actually doing.
  def amortizable?
    # `account` first: original_balance reads through it, and a Loan can exist
    # without one (Loan.new in a form, a fixture built in isolation). #2984's
    # `rate_type == "fixed"` guard happened to short-circuit before that read;
    # widening the rate types removed the accident, so the requirement is
    # stated rather than relied upon.
    account.present? &&
      rate_type.present? &&
      interest_rate.present? &&
      term_months.to_i.positive? &&
      term_months.to_i <= Loan::Simulator::MAX_PERIODS &&
      original_balance.amount.positive?
  end

  private def rate_changes_must_be_parseable
    Array(invalid_rate_changes).each do |row|
      errors.add(:base, I18n.t("activerecord.errors.models.loan.invalid_rate_change"))
      break
    end
  end

  private def rate_changes_must_not_precede_origination
    errors.add(:base, :rate_change_before_origination) if rate_changes_precede_origination?
  end

  private def rate_changes_precede_origination?
    return false unless variable_rate_type?
    rate_changes = variable_rates
    return false if rate_changes.empty?

    loan_origination_date = origination_date_for_validation
    loan_origination_date.present? && rate_changes.any? { |date, _rate| date < loan_origination_date }
  end

  # #origination_date, for a validation. Nil when there is no account to read
  # it from yet.
  private def origination_date_for_validation
    return start_date if start_date.present?

    loan_account = account_for_validation
    return nil unless loan_account

    loan_account.first_valuation&.date || loan_account.opening_anchor_date
  end

  # The loan's account, for a validation. Nil before one is attached.
  #
  # Do not call `account` in a validation. Loan validations can run before a
  # separate Account is attached; caching that missing has_one result leaves
  # the later persisted Loan unable to see its Account through the
  # association.
  private def account_for_validation
    association(:account).target || association(:account).scope.first
  end

  # Whether the repayment can differ from one payment to the next: the rate
  # can move, or a term change is recorded. Such a loan has no single monthly
  # payment, only the one in force on a date.
  def repayment_varies?
    variable_rate_type? || term_changes?
  end

  # Whether the loan's balance comes from the ledger replay, which takes
  # interest out of a payment before principal: the replay can run for this
  # loan and the family has the preview on. A sync is background work with no
  # `Current.user`, so the family rollup is the right preview check.
  def principal_replay_active?
    account.present? && account.family.preview_features_enabled? && PrincipalPayments.applies_to?(self)
  end

  # Whether this loan's rate can move over its life. The one place the answer
  # is defined -- callers must not compare rate_type to a string. Anything
  # non-blank that is not "fixed" counts, so a provider's own vocabulary is
  # variable rather than unknown (see the constants above).
  def variable_rate_type?
    rate_type.present? && rate_type != FIXED_RATE_TYPE
  end

  # Recorded rate changes as [Date, BigDecimal] pairs, oldest first. The one
  # place the column is parsed: RateResolver and the form rows read these
  # pairs rather than the raw JSON, so every reader agrees on what a row means.
  def variable_rates
    parse_rate_schedule(variable_rate_schedule)
  end

  private def parse_rate_schedule(schedule)
    (schedule || {})
      .map { |date, rate| [ Date.iso8601(date.to_s), BigDecimal(rate.to_s) ] }
      .sort_by(&:first)
  end

  # The rate in force on a given date: the latest change effective on or before
  # it, falling back to the loan's own rate before any change applies. One
  # implementation of that lookup, RateResolver's, so the Overview tab and the
  # schedule cannot disagree about which rate a date carries.
  def current_variable_rate(as_of = Date.current)
    RateResolver.for(self).accrual_rate_for(as_of)
  end

  # Account updates can save their nested loan, and loan saves touch the account.
  # Always lock the account first so both paths acquire rows in the same order.
  # A bare save of a persisted loan takes the reverse order (Loan, then Account
  # through Accountable's `touch: true`), so write existing loans through this
  # helper or two writers can deadlock.
  # Nested provider writes share the locks without reloading assigned values.
  def with_schedule_lock
    return yield if new_record? || @schedule_lock_held

    self.class.transaction do
      association(:account).scope.lock.pick(:id)
      with_lock do
        @schedule_lock_held = true
        begin
          yield
        ensure
          @schedule_lock_held = false
        end
      end
    end
  end

  # Provider updates may have been assembled from an older Loan instance.
  # Apply only their dated changes to the schedule read under the row lock.
  def enrich_attributes(attrs, **options)
    key = attrs.keys.find { |name| name.to_s == "variable_rate_schedule" }
    baseline = (variable_rate_schedule || {}).stringify_keys
    with_schedule_lock do
      updates = key ? attrs.merge(key => merge_rate_schedule(attrs[key], baseline: baseline)) : attrs
      super(updates, **options)
    end
  end

  # Keep the rendered schedule so a form can delete its own rows without
  # deleting dates a provider added after the form was opened.
  def rate_schedule_snapshot
    (variable_rate_schedule_in_database || {}).to_json
  end

  def rate_schedule_snapshot=(snapshot)
    @rate_schedule_snapshot = snapshot
    @rate_schedule_reconciliation = nil
  end

  # What a provider should write when it reports this variable loan's rate on
  # `as_of`, or nil when there is nothing to write. Writes nothing itself, so
  # the provider's own writer keeps locks, provenance and refusal handling.
  #
  # - A first sighting (no base rate yet) sets the base rate: a first reading
  #   is not evidence that the rate moved on any particular day.
  # - A rate equal to the one in force on `as_of` is not a change. A row
  #   already dated `as_of` is the rate in force on `as_of`, so this also
  #   covers a second sync on the same day.
  # - Otherwise the change is a row dated `as_of`. The base rate stays, since
  #   replacing it would re-price every period before the change.
  # - A loan that is not variable gets nil; what a fixed loan does with a
  #   reported rate is the caller's decision.
  #
  # Rounded to three places, the precision of `interest_rate`, so a reading a
  # hair off the stored rate is not taken for a change on every sync.
  #
  # A rate outside 0..MAX_INTEREST_RATE gets nil. The form rejects one, and
  # nothing checks a schedule written any other way, so a provider reporting
  # -1% or 150% has sent something other than a rate. So has one that is not
  # a number at all, which gets nil too rather than raising out of the sync.
  # The bound is checked before rounding, which would otherwise carry -0.0004
  # or 100.0004 onto 0 or 100.
  def variable_rate_update_for(reported_rate, as_of:)
    return nil if reported_rate.nil? || !variable_rate_type?

    rate = begin
      BigDecimal(reported_rate.to_s)
    rescue ArgumentError, TypeError, FloatDomainError
      nil
    end
    return nil unless rate&.finite? && rate.between?(0, MAX_INTEREST_RATE)

    rate = rate.round(3)
    return { interest_rate: rate } if interest_rate.blank?

    in_force = current_variable_rate(as_of)
    return nil if in_force.present? && BigDecimal(in_force.to_s) == rate

    schedule = (variable_rate_schedule || {}).stringify_keys
    { variable_rate_schedule: schedule.merge(as_of.to_date.iso8601 => rate.to_s("F")) }
  end

  # Rows the form submitted that could not be parsed. Kept so the save can be
  # rejected and the form re-rendered with what the user actually typed --
  # dropping them silently loses a typo'd row between submit and redisplay,
  # and the user is never told which one went.
  attr_reader :invalid_rate_changes

  validate :rate_changes_must_be_parseable
  validate :rate_changes_must_not_precede_origination
  validate :rate_schedule_snapshot_must_be_valid
  before_validation :merge_submitted_rate_changes
  after_save :clear_rate_submission

  # Assembles variable_rate_schedule from the form's rows.
  #
  # Keyed by effective date, so re-entering a date replaces that row rather
  # than adding a second one for the same day -- two rates in force on one date
  # is not a state the schedule can represent, and silently keeping both would
  # make which one wins depend on hash ordering.
  #
  # A submission from the form always carries its hidden sentinel, a bare
  # `rate_changes[]` with no value. Rack parses that as "" and strong
  # parameters drop it, so what arrives here when the user removed every row
  # is an empty array -- which correctly clears the schedule. Absent the
  # sentinel, removing the last row would send no `rate_changes` key at all,
  # nested assignment would never call this, and the removed rows would stay
  # persisted. Blank rows that do reach this method (a row the user added and
  # left empty) are skipped for the same reason.
  def rate_changes=(rows)
    invalid = []

    parsed = Array(rows).each_with_object({}) do |row, acc|
      next unless row.respond_to?(:[]) && !row.is_a?(String)

      date = row[:effective_date].presence || row["effective_date"].presence
      rate = row[:rate].presence || row["rate"].presence
      next if date.blank? && rate.blank?

      begin
        raise ArgumentError, "incomplete" if date.blank? || rate.blank?

        # The form's own input already declares `min="0" max="100"`, so this is
        # the same contract enforced where a crafted PATCH cannot skip it. A
        # negative or absurd rate parses perfectly well and then produces a
        # schedule nobody can act on, which is worse than a rejected row.
        parsed_rate = BigDecimal(rate.to_s)
        unless parsed_rate.finite? && parsed_rate >= 0 && parsed_rate <= MAX_INTEREST_RATE
          raise ArgumentError, "rate out of range"
        end

        # ISO 8601 only, as variable_rates reads it back. Date.parse would
        # accept "1" as the first of the current month.
        acc[Date.iso8601(date.to_s).iso8601] = parsed_rate.to_s("F")
      rescue ArgumentError, TypeError, Date::Error, FloatDomainError
        invalid << { effective_date: date.to_s, rate: rate.to_s }
      end
    end

    @invalid_rate_changes = invalid
    @submitted_rate_changes = parsed
    @rate_schedule_reconciliation = nil
    self.variable_rate_schedule = parsed
  end

  # Assigns the reconciled schedule once per submission. Later validations
  # leave the attribute alone, so a value assigned after the first one stays.
  private def merge_submitted_rate_changes
    reconciliation = rate_schedule_reconciliation
    return if reconciliation.nil? || reconciliation[:applied]

    self.variable_rate_schedule = reconciliation[:schedule]
    reconciliation[:applied] = true
  end

  # The submitted rows applied to the schedule read from the database, or that
  # schedule unchanged when the snapshot is malformed. Computed once per
  # submission without assigning attributes, so the form can render it before
  # validations run. Nil when there is no snapshot to reconcile against.
  private def rate_schedule_reconciliation
    return unless @submitted_rate_changes && @rate_schedule_snapshot

    @rate_schedule_reconciliation ||= begin
      baseline = JSON.parse(@rate_schedule_snapshot)
      raise JSON::ParserError unless baseline.is_a?(Hash)

      schedule = merge_rate_schedule(
        @submitted_rate_changes, baseline: baseline,
        current: variable_rate_schedule_in_database
      )
      { valid: true, schedule: schedule, applied: false }
    rescue JSON::ParserError, TypeError
      { valid: false, schedule: variable_rate_schedule_in_database || {}, applied: false }
    end
  end

  private def rate_schedule_snapshot_must_be_valid
    errors.add(:base, :invalid_rate_schedule_snapshot) if rate_schedule_reconciliation&.dig(:valid) == false
  end

  # Applies a submitter's edits to the schedule as it is now, given the
  # baseline the submitter saw. A submitted row equal to its baseline rate is
  # unchanged and does not overwrite the current value. A baseline date left
  # out of the submission deletes only the rate the submitter saw: if someone
  # else has changed that date since, their rate is kept. Any other submitted
  # row wins.
  private def merge_rate_schedule(submitted, baseline:, current: variable_rate_schedule)
    baseline = (baseline || {}).stringify_keys
    submitted = (submitted || {}).stringify_keys
    current = (current || {}).stringify_keys
    changed = submitted.reject { |date, rate| baseline.key?(date) && same_rate?(baseline[date], rate) }
    removed = (baseline.keys - submitted.keys).select do |date|
      current.key?(date) && same_rate?(current[date], baseline[date])
    end
    current.except(*removed).merge(changed)
  end

  # Compares rates by value, so "6", "6.0" and "0.6e1" are the same rate.
  # Values that do not parse as numbers compare as text.
  private def same_rate?(left, right)
    left_rate = BigDecimal(left.to_s, exception: false)
    right_rate = BigDecimal(right.to_s, exception: false)
    left_rate && right_rate ? left_rate == right_rate : left.to_s == right.to_s
  end

  private def clear_rate_submission
    @rate_schedule_snapshot = nil
    @submitted_rate_changes = nil
    @rate_schedule_reconciliation = nil
  end

  # The form reaches this record through Account's nested attributes, which
  # validate it only when it has changes. Resubmitting the stored rows plus a
  # typo'd one leaves `variable_rate_schedule` equal to its stored value, so
  # without this the account saved, the typo'd row vanished, and the
  # validation above only fired when some other field happened to change.
  #
  # Autosave asks this on every save of the parent Account. The origination
  # check can load the Account and its first valuation, but only for a variable
  # loan that has recorded rate changes and no start date; every other loan
  # answers from its own attributes.
  #
  # Assigned term change rows count as a change even when they equal the
  # stored ones. A loan is saved before its account on create, when the term
  # change checks that need the account cannot run. The form's create runs
  # them through #term_changes_fit_account?; for a loan created any other
  # way, a family import included, they run on the first form save, whatever
  # it changes. The assignment counts until the loan has saved once: a later
  # save of the account in the same request must not save the loan again,
  # which would clear the saved changes `lock_saved_attributes!` reads.
  def changed_for_autosave?
    super || invalid_rate_changes.present? || rate_changes_precede_origination? ||
      (@rate_schedule_snapshot.present? && !@submitted_rate_changes.nil?) ||
      @term_changes_assigned == true
  end

  after_save :clear_term_change_submission
  after_commit { @term_changes_baseline = nil }

  # Form rows, in a shape the form can render without parsing anything.
  #
  # Rendered for every rate type, including fixed: switching a loan to fixed
  # leaves its recorded changes in the column, `current_variable_rate` ignores
  # them, and the form hides and disables the section. They are retained rather
  # than deleted so switching back reveals them, and a save then resubmits them
  # instead of the sentinel alone, which would clear them.
  #
  # Invalid rows come back too, so a rejected save redisplays what was typed.
  def rate_change_rows
    # A balance failure can render before validations run, so rows come from
    # the pending reconciliation until it is assigned. Reading them assigns
    # nothing and adds no errors; validation owns both.
    reconciliation = rate_schedule_reconciliation
    schedule = reconciliation && !reconciliation[:applied] ? reconciliation[:schedule] : variable_rate_schedule
    parse_rate_schedule(schedule).map { |date, rate| { effective_date: date.iso8601, rate: rate.to_s("F") } } +
      Array(invalid_rate_changes)
  end

  # Term change rows the form submitted that could not be read, kept for the
  # same reason as #invalid_rate_changes.
  attr_reader :invalid_term_changes

  # Term change rows the form submitted with a date an earlier row in the
  # same submit already has. Refused and kept for the form, so neither row
  # is lost.
  attr_reader :duplicate_term_changes

  validate :term_changes_must_be_valid

  # The recorded term changes as they will be after a save, oldest first: rows
  # the form removed are left out and rows it added are in.
  def active_term_changes
    term_changes.reject(&:marked_for_destruction?).select(&:effective_date).sort_by(&:effective_date)
  end

  # Whether a recorded change moves the schedule. A row that records only
  # when a fixed period ends does not.
  def term_changes?
    term_changes.any? { |change| !change.marked_for_destruction? && change.effective_date && change.changes_schedule? }
  end

  # The term changes the schedule follows, oldest first.
  def schedule_term_changes
    active_term_changes.select(&:changes_schedule?)
  end

  # The day the terms in force on `as_of` stop being fixed: the end date of
  # the latest term change with one that has taken effect, or the day the
  # next fixed period starts when that comes first (an early renewal). Only
  # a row with an end date of its own starts a period: a payment the lender
  # announced after an extra repayment leaves the period running. Nil when
  # no end date is recorded, or when that day has passed and the terms that
  # followed are not recorded yet.
  def current_term_end_date(as_of: Date.current)
    periods = active_term_changes.select(&:term_end_date)
    end_date = periods.reverse_each.find { |row| row.effective_date <= as_of }&.term_end_date
    return nil if end_date.nil? || end_date < as_of

    next_period = periods.find { |row| row.effective_date > as_of }
    [ end_date, next_period&.effective_date ].compact.min
  end

  # Where the loan stands when the terms in force stop being fixed: that date
  # and what the projection leaves owing on it, a repayment due that day
  # included. Nil without a recorded end date or without a balance to
  # project. `projection`, when given, is this loan's for the same `as_of`.
  def current_term_end(as_of: Date.current, projection: nil)
    date = current_term_end_date(as_of: as_of)
    return nil if date.nil?

    balance = (projection || payoff_projection(as_of: as_of)).balance_on(date)
    balance && TermEnd.new(date: date, balance: balance)
  end

  # Replaces the loan's term changes with the form's rows, as #rate_changes=
  # does for rate changes. Keyed by effective date: a stored row with the same
  # date is updated and the others are removed on save. Two rows with one
  # date in the same submit are refused.
  #
  # With a #term_changes_snapshot= the rows are the edits made to the rows in
  # that snapshot, and a row somebody else saved since is kept.
  #
  # The form sends a bare `term_change_rows[]` sentinel, so removing every row
  # still calls this with an empty array and clears them.
  def term_change_rows=(rows)
    @submitted_term_changes, @invalid_term_changes, @duplicate_term_changes = read_term_change_rows(rows)
    apply_submitted_term_changes
  end

  # The stored rows the form renders, sent back with the submission. After a
  # rejected submission these are the rows it was applied to, because the form
  # then shows the result.
  def term_changes_snapshot
    (@term_changes_baseline || term_change_form_rows(term_changes.select(&:persisted?))).to_json
  end

  def term_changes_snapshot=(snapshot)
    @term_changes_snapshot = snapshot
    apply_submitted_term_changes if @submitted_term_changes
  end

  # The submitted rows by date, the rows that could not be read, and the rows
  # with a date an earlier one already has.
  private def read_term_change_rows(rows)
    invalid = []
    duplicates = []

    parsed = Array(rows).each_with_object({}) do |row, acc|
      # The form's blank sentinel is a String; an import can carry anything.
      next unless row.is_a?(Hash) || row.is_a?(ActionController::Parameters)

      values = TERM_CHANGE_ROW_FIELDS.index_with { |field| row[field].presence || row[field.to_s].presence }
      next if values.values.all?(&:blank?)

      begin
        date = parse_term_change_date(values[:effective_date])
        attributes = TermChange::AMOUNTS.index_with { |amount| parse_term_change_amount(values[amount]) }
        attributes[:payment_after] = parse_term_change_payment_after(values[:payment_after], attributes)
        attributes[:term_end_date] = (parse_term_change_date(values[:term_end_date]) if values[:term_end_date].present?)
        if acc.key?(date)
          duplicates << values.transform_values(&:to_s)
        else
          acc[date] = attributes
        end
      rescue ArgumentError, TypeError, Date::Error, FloatDomainError
        invalid << values.transform_values(&:to_s)
      end
    end

    [ parsed, invalid, duplicates ]
  end

  # A row equal to the one in the snapshot is not an edit and leaves the
  # stored row as it is now. A snapshot row left out of the submission is
  # removed only while it still holds the values the form showed. Any other
  # submitted row wins. Without a snapshot the stored rows are the baseline,
  # so the submission replaces them all.
  private def apply_submitted_term_changes
    # Assigned twice before a save, the second call starts from the stored
    # rows again rather than from the first call's removals.
    association(:term_changes).reset if @term_changes_assigned
    @term_changes_assigned = true

    stored = term_changes.index_by(&:effective_date)
    @term_changes_baseline = term_change_form_rows(stored.values)
    current, * = read_term_change_rows(@term_changes_baseline)
    baseline = @term_changes_snapshot.nil? ? current : read_term_changes_snapshot

    @submitted_term_changes.each do |date, attributes|
      next if attributes == baseline[date]

      (stored[date] || term_changes.build(effective_date: date)).assign_attributes(attributes)
    end
    (baseline.keys - @submitted_term_changes.keys).each do |date|
      stored[date].mark_for_destruction if stored[date] && current[date] == baseline[date]
    end

    @term_changes_dirty = term_changes.any? do |change|
      change.new_record? || change.changed? || change.marked_for_destruction?
    end
    # The balance follows the schedule, and the schedule reads only the date
    # and the amounts. A fixed-until date on its own moves neither.
    @schedule_term_changes_dirty = term_changes.any? do |change|
      if change.new_record? || change.marked_for_destruction?
        change.changes_schedule?
      else
        (change.changed & TERM_CHANGE_SCHEDULE_ATTRIBUTES).any?
      end
    end
    @amortization_schedule = nil
    @insurance = nil
  end

  private def clear_term_change_submission
    @term_changes_assigned = false
    @submitted_term_changes = nil
    @term_changes_snapshot = nil
  end

  # A snapshot that cannot be read shows no rows, so it removes none.
  private def read_term_changes_snapshot
    rows = JSON.parse(@term_changes_snapshot)
    read_term_change_rows(rows.is_a?(Array) ? rows : []).first
  rescue JSON::ParserError, TypeError
    {}
  end

  # Form rows for the term changes, invalid ones included, so a rejected save
  # redisplays what was typed.
  def term_change_rows
    term_change_form_rows(active_term_changes) + Array(duplicate_term_changes) + Array(invalid_term_changes)
  end

  # A whole amount is shown without its ".0".
  private def term_change_form_rows(changes)
    changes.map do |change|
      {
        effective_date: change.effective_date.iso8601,
        **TermChange::AMOUNTS.index_with { |amount| change[amount]&.to_s("F")&.delete_suffix(".0") },
        payment_after: change.payment_after,
        term_end_date: change.term_end_date&.iso8601
      }
    end
  end

  TERM_CHANGE_ROW_FIELDS = ([ :effective_date ] + TermChange::AMOUNTS + [ :payment_after, :term_end_date ]).freeze
  TERM_CHANGE_SCHEDULE_ATTRIBUTES = ([ :effective_date ] + TermChange::AMOUNTS + [ :payment_after ]).map(&:to_s).freeze

  # ISO 8601 only, as for rate changes, and a date the column can hold.
  private def parse_term_change_date(value)
    date = Date.iso8601(value.to_s)
    raise ArgumentError, "date out of range" unless TermChange::DATE_RANGE.cover?(date)

    date
  end

  private def parse_term_change_amount(value)
    return nil if value.blank?

    amount = BigDecimal(value.to_s)
    raise ArgumentError, "not a finite amount" unless amount.finite?
    # Refused here, not by the model: the form would print an amount such as
    # 1e400000000 back in full.
    raise ArgumentError, "amount out of range" unless amount.abs < TermChange::AMOUNT_LIMIT

    # To the column's scale, so the validations judge the amount that would be
    # stored: an extra repayment of 0.00001 is stored as zero.
    amount.round(TermChange::AMOUNT_SCALE)
  end

  # The choice counts only on a row that leaves the payment open. A payment
  # typed next to it says more, and a row without a change to the balance has
  # nothing to choose for.
  private def parse_term_change_payment_after(value, amounts)
    return nil if value.blank? || !TermChange.leaves_payment_open?(amounts)
    raise ArgumentError, "unknown choice" unless TermChange::PAYMENT_CHOICES.include?(value.to_s)

    value.to_s
  end

  # True while assigned rows wait for a save, or a term change is why the
  # last validation failed. A form that comes back after a rejected submit
  # opens the section on them.
  def unsaved_term_changes?
    @term_changes_dirty == true || invalid_term_changes.present? || duplicate_term_changes.present? ||
      @term_change_refused == true
  end

  # A row that could not be read, then two rows with one date, then the first
  # row that is invalid on its own or dated too early for the loan, then the
  # checks that need the account: a row fixed until after the end of the
  # term, and those that read the schedule (#term_change_schedule_refusal).
  # Checked when rows were assigned or the start date moves, which can leave
  # a stored row outside the loan's term; any other save has nothing new to
  # check and skips the query.
  private def term_changes_must_be_valid
    @term_change_refused = false
    refusal = term_change_refusal
    return if refusal.nil?

    @term_change_refused = true
    errors.add(:base, refusal)
  end

  # A loan being created is saved before its account, and some of the checks
  # need the account: the origination date of a loan without a start date,
  # the end of the loan's term and the schedule a payment is measured
  # against. Account.create_and_sync asks again here once the account and its
  # opening balance exist. False, with the error on the loan, when a row is
  # refused.
  def term_changes_fit_account?
    return true if active_term_changes.empty?

    forget_account_reads
    refusal = term_change_refusal(recheck: true)
    # The check read the account through its own copy of the record, inside
    # a creation that a refusal rolls back. Neither is kept.
    forget_account_reads
    return true if refusal.nil?

    @term_change_refused = true
    errors.add(:base, refusal)
    false
  end

  private def forget_account_reads
    association(:account).reset
    @amortization_schedule = nil
    @insurance = nil
  end

  # The error key or message for the first term change that cannot be saved.
  # `recheck` reads the stored rows although none was assigned.
  private def term_change_refusal(recheck: false)
    return :invalid_term_change if invalid_term_changes.present?
    return :duplicate_term_change_date if duplicate_term_changes.present?
    return unless recheck || @term_changes_assigned || will_save_change_to_start_date?

    origin = origination_date_for_validation
    active_term_changes.each do |change|
      if origin.present?
        # The balance on the day the loan began is its opening balance, so a
        # change that day has nothing to change. A row that records only the
        # end of the period the loan opened with is dated that day.
        return :term_change_not_after_origination if change.changes_schedule? && change.effective_date <= origin
        return :term_change_before_origination if change.effective_date < origin
      end
      return change.errors.full_messages.first if (change.new_record? || change.changed?) && change.invalid?
    end

    term_change_schedule_refusal
  end

  # The checks that need the account: the end of the loan's term, then the
  # ones that read the schedule. A provider's term or rate update does not
  # check the stored rows, so a restore leaves these to the next form save.
  #
  # A fixed period cannot outlast the loan's term. A year typed wrong is the
  # usual cause, and the chart would stretch to hold it.
  #
  # A payment below the interest would let the balance grow. The schedule
  # would charge interest on that growth and the ledger replay would not, so
  # the two could not agree.
  #
  # The schedule ends on its last payment: the last of the term, or an earlier
  # one that repaid the loan. It does not read a row dated after that, nor an
  # extra repayment once the loan is repaid (by a balance confirmed at zero,
  # or by that day's payment), so such a row is refused instead of stored
  # without effect.
  private def term_change_schedule_refusal
    return if active_term_changes.empty?
    # These checks wait for the account, which a loan being created or
    # restored does not have yet. #term_changes_fit_account? asks again once
    # it does; a restore leaves them to the next form save.
    return unless account_for_validation
    # A loan saved before its account existed can still hold that absence.
    association(:account).reset if association(:account).target.nil?

    origin = origination_date_for_validation
    if origin.present? && term_months.to_i.between?(1, Simulator::MAX_PERIODS)
      maturity = origin >> term_months
      return :term_change_fixed_past_maturity if active_term_changes.any? { |change| change.term_end_date && change.term_end_date > maturity }
    end

    schedule = amortization_schedule
    return if schedule.blank?
    return :term_change_payment_below_interest if schedule.lender_payment_below_interest?

    last_payment_date = schedule.payments.last&.date
    return :term_change_after_last_payment if last_payment_date && active_term_changes.last.effective_date > last_payment_date
    return :term_change_repayment_after_payoff if schedule.repayment_after_payoff?

    # Only a balance confirmed for the last payment date can leave the loan
    # owing: the final payment otherwise settles whatever is left.
    :term_change_balance_after_last_payment if last_payment_date && schedule.payoff_date.nil?
  end

  def amortization_schedule
    @amortization_schedule ||= AmortizationSchedule.for(self)
  end

  # Mirrored from the engine so the model and the simulator cannot drift: the
  # engine owns what the conventions mean, the model owns what a user may store.
  DAY_COUNT_CONVENTIONS = Simulator::DAY_COUNT_CONVENTIONS.map(&:to_s).freeze
  DEFAULT_DAY_COUNT_CONVENTION = Simulator::DEFAULT_DAY_COUNT_CONVENTION.to_s

  # The columns AmortizationSchedule.for reads from the loan itself. Assigning
  # any of them drops the memoised schedule, as reload does, so a read after the
  # change answers with the new terms rather than the ones it was built from.
  SCHEDULE_INPUTS = %i[interest_rate term_months rate_type start_date variable_rate_schedule day_count_convention].freeze

  validates :day_count_convention, inclusion: { in: DAY_COUNT_CONVENTIONS }

  SCHEDULE_INPUTS.each do |input|
    define_method(:"#{input}=") do |value|
      @amortization_schedule = nil
      @insurance = nil
      super(value)
    end
  end

  # The premium is charged against the schedule, so it goes stale for both its
  # own inputs and the schedule's.
  INSURANCE_INPUTS = %i[insurance_rate insurance_rate_type].freeze

  INSURANCE_INPUTS.each do |input|
    define_method(:"#{input}=") do |value|
      @insurance = nil
      super(value)
    end
  end

  # The balance replay reads these columns, and the term changes through the
  # insurance premium, which follows the schedule. A save without a sync leaves the stored rows on the old
  # calculation until the next scheduled sync.
  BALANCE_INPUTS = (SCHEDULE_INPUTS + INSURANCE_INPUTS + %i[initial_balance principal_only_transfers]).freeze

  # `lock_saved_attributes!` saves the loan a second time in the same
  # transaction. A commit condition that reads saved changes would see only
  # that second save, so remember the input change until the commit runs.
  after_update :remember_balance_input_change
  after_update_commit :sync_balance_after_change, if: :balance_inputs_changed?
  after_commit :forget_term_change_edits
  after_rollback :forget_balance_input_change

  private def remember_balance_input_change
    return unless @schedule_term_changes_dirty || BALANCE_INPUTS.any? { |input| saved_change_to_attribute?(input) }

    @balance_inputs_changed = true
  end

  private def balance_inputs_changed?
    @balance_inputs_changed == true
  end

  private def sync_balance_after_change
    @balance_inputs_changed = false
    return unless account

    # A running sync cannot widen its window, so reusing it would keep the
    # balance seeded from the old window. Mark it for a full sync after it
    # finishes.
    if (sync = account.syncs.visible.where(status: "syncing").first)
      sync.update!(full_resync_requested: true)
      # The sync can finish between the lookup and the update. Its own
      # completion check may already have run, so queue the full sync here.
      account.sync_later unless sync.reload.syncing?
    else
      account.sync_later
    end
  end

  private def forget_balance_input_change
    @balance_inputs_changed = false
    forget_term_change_edits
  end

  # Assigned rows stop being edits once the save commits, whether or not it
  # queued a sync.
  private def forget_term_change_edits
    @term_changes_dirty = false
    @schedule_term_changes_dirty = false
  end

  def reload(*)
    @amortization_schedule = nil
    @insurance = nil
    clear_rate_submission
    clear_term_change_submission
    @term_changes_baseline = nil
    @term_changes_dirty = false
    @schedule_term_changes_dirty = false
    @term_change_refused = false
    @invalid_term_changes = nil
    @duplicate_term_changes = nil
    super
  end

  # The insurance policy charged alongside this loan's instalments, or nil when
  # no premium is recorded. Read #total_insurance for a figure that is always
  # money.
  def insurance
    @insurance ||= Loan::Insurance.for(self)
  end

  def total_insurance
    insurance&.total || Money.new(0, account.currency)
  end

  # Everything the loan costs the borrower: what the schedule has them repay
  # (principal and interest, the Schedule tab's own "Total Cost") plus the
  # premium charged alongside. Read off the schedule rather than re-added from
  # its parts, so with no premium the two figures are the same figure. Nil when
  # there is no schedule to read an interest figure from, because a cost
  # without interest in it would understate the loan rather than decline to
  # answer. Nil too when the schedule ends with the loan still owing.
  def total_cost
    total_paid = amortization_schedule&.total_paid
    total_paid && total_paid + total_insurance
  end

  # How far into the term the loan is, measured from origination rather than
  # from `start_date` alone: a loan drawn down before the account tracking it
  # was created has no start_date, and #origination_date already answers that
  # from the account's first valuation.
  #
  # A month counts once it has been served in full, so a loan originated on the
  # 15th is one month in on the 15th of the next month, not on the 1st. Clamped
  # to the term: a loan running past its last payment is finished, not further
  # in than it can be.
  def months_elapsed(as_of: Date.current)
    origin = origination_date
    return 0 if origin.nil? || term_months.nil? || as_of < origin

    months = (as_of.year * 12 + as_of.month) - (origin.year * 12 + origin.month)
    months -= 1 if origin + months.months > as_of

    months.clamp(0, term_months)
  end

  def remaining_months(as_of: Date.current)
    return nil if term_months.nil?

    [ term_months - months_elapsed(as_of: as_of), 0 ].max
  end

  def finished?(as_of: Date.current)
    return nil if term_months.nil?

    months_elapsed(as_of: as_of) >= term_months
  end

  # What is still owed after a given scheduled payment, read off the schedule
  # rather than re-derived, so it cannot drift from the table beside it.
  def remaining_balance_at(payment_number)
    return nil unless payment_number&.positive?

    amortization_schedule&.payments&.dig(payment_number - 1)&.ending_balance
  end

  # One instalment, split into what it repays, what it costs and what it
  # insures, with each part as a share of the whole. Defaults to the payment
  # the loan is on as of `as_of`, which the caller supplies so the instalment
  # agrees with every other figure it shows for that date.
  #
  # The ratios are for a progress bar, so they are floats summing to 1 rather
  # than money. A zero payment -- an interest-free loan repaid in full by its
  # opening instalment -- gives zeroes rather than a division by zero.
  def payment_breakdown(payment_number: nil, as_of: Date.current)
    schedule = amortization_schedule
    return nil if schedule.nil?

    if payment_number.nil?
      # A finished loan is on no instalment; the clamp below would otherwise
      # answer with the final, already-paid one as though it were current. The
      # same holds once a schedule that rounding cleared early has run out,
      # though the term has not.
      elapsed = months_elapsed(as_of: as_of)
      return nil if elapsed >= term_months || elapsed >= schedule.payments.size

      payment_number = elapsed + 1
    end

    payment = schedule.payments[payment_number.clamp(1, schedule.payments.size) - 1]
    return nil if payment.nil?

    premium = insurance&.premium_for(payment.number)&.amount || Money.new(0, account.currency)
    total = payment.principal + payment.interest + premium

    {
      number: payment.number,
      date: payment.date,
      principal: payment.principal,
      interest: payment.interest,
      insurance: premium,
      total: total,
      ratios: payment_ratios(payment, premium, total)
    }
  end

  # What has actually been repaid by `as_of`, split into principal and
  # interest. This is the cumulative counterpart to `payment_breakdown`.
  #
  # Gated on the family preview flag: the balance change and this card must
  # describe the same loan.
  def paid_breakdown(as_of: Date.current)
    return nil if amortization_schedule.nil?
    return nil unless account.family.preview_features_enabled?

    PaidBreakdown.new(self, as_of: as_of)
  end

  # How much of what was borrowed has been repaid, as a fraction, measured
  # against the account's current balance rather than the schedule: the
  # schedule says what was promised, the balance says what happened.
  def balance_paid_ratio
    borrowed = original_balance.amount
    return nil unless borrowed.positive?

    balance = account&.balance
    return nil if balance.nil?

    (1 - balance.abs.fdiv(borrowed)).clamp(0.0, 1.0)
  end

  # Segments for the repayment ring, in the shape the shared donut-chart
  # controller takes. Nil when the paydown cannot be computed, which is the
  # view's cue to leave the ring out rather than draw an empty one.
  def to_donut_segments
    ratio = balance_paid_ratio
    return nil if ratio.nil?

    [
      { color: "var(--color-warning)", amount: ratio, id: "paid" },
      { color: "var(--budget-unused-fill)", amount: 1 - ratio, id: "unused" }
    ]
  end

  # The same segments as JSON, which is what the shared donut-chart controller
  # reads. Mirrors Budget#to_donut_segments_json so the two ring call sites
  # hand the controller the same shape.
  def to_donut_segments_json
    to_donut_segments&.to_json
  end

  # Nil for a negative opening balance too: imports can record one, and it is
  # no amount borrowed to measure a deposit against.
  def initial_leverage_ratio
    return nil unless down_payment&.positive?

    borrowed = original_balance.amount
    return nil unless borrowed.positive?

    borrowed.fdiv(down_payment)
  end

  def leverage_band
    ratio = initial_leverage_ratio
    return nil if ratio.nil?

    LEVERAGE_BANDS.find { |_band, range| range.cover?(ratio) }&.first
  end

  # Today's balance as a percentage of what the asset cost: the amount borrowed
  # plus the deposit. That is the purchase price, not today's value: a loan
  # carries no link to the property it financed, so a revaluation does not move
  # this. Nil without a down payment for the same reason leverage is: a price
  # we only know half of is not a price. Nil without a balance too, since an
  # unknown balance is not a loan paid off.
  #
  # Reads the recorded principal rather than original_balance, whose fallback
  # to the first valuation can be a part-repaid balance. That would understate
  # the price and show the loan as further from paid off than it is.
  def loan_to_value_percentage
    return nil unless down_payment&.positive? && initial_balance&.positive?

    balance = account&.balance
    return nil if balance.nil?

    [ balance, 0 ].max.fdiv(initial_balance + down_payment) * 100
  end

  # Where the loan is heading from today's balance, optionally with an extra
  # amount paid weekly, fortnightly or with every repayment. Not memoised:
  # each argument makes each call a different question.
  def payoff_projection(as_of: Date.current, extra: nil, extra_frequency: "monthly")
    PayoffProjection.new(self, as_of: as_of, extra: extra, extra_frequency: extra_frequency)
  end

  # The date the loan was drawn down. Recorded explicitly when the borrower
  # knows it -- a loan is often drawn down before the account tracking it is
  # created -- and otherwise taken from the account's first valuation (the
  # opening balance), falling back to the opening anchor.
  def origination_date
    start_date || account.first_valuation&.date || account.opening_anchor_date
  end

  # What the loan was written for, which is not always what the account has
  # been seen holding.
  #
  # `initial_balance` is the recorded contractual principal. The account form
  # writes it beside the opening valuation and the demo generator does the
  # same, so for anything created here the two agree. Plaid's student-loan
  # import writes `origination_principal_amount` into it, and there they can
  # disagree by the whole of the repayment history: a loan imported after
  # years of payments has a first tracked valuation part way down the curve,
  # not the amount borrowed.
  #
  # Every figure measured against what was borrowed reads this: the schedule's
  # principal, the insurance base, how much has been repaid, and the leverage
  # against the deposit. Taking the first valuation instead understated all of
  # them, for the whole life of the loan, and the wrong principal was
  # amortised from the real origination date -- so the error was spread across
  # the loan's actual history rather than being visibly recent.
  #
  # Falls back to the first tracked valuation when no principal was recorded,
  # which is every loan whose import does not send one. Non-positive counts as
  # unrecorded: an import can write a zero or a negative, and neither is an
  # amount borrowed.
  def original_balance
    recorded_principal = initial_balance
    return Money.new(recorded_principal, account.currency) if recorded_principal&.positive?

    Money.new(account.first_valuation_amount, account.currency)
  end

  private def payment_ratios(payment, premium, total)
    return { principal: 0.0, interest: 0.0, insurance: 0.0 } unless total.amount.positive?

    whole = total.amount.to_f

    {
      principal: payment.principal.amount.to_f / whole,
      interest: payment.interest.amount.to_f / whole,
      insurance: premium.amount.to_f / whole
    }
  end

  class << self
    def color
      "#D444F1"
    end

    def icon
      "hand-coins"
    end

    def classification
      "liability"
    end
  end
end
