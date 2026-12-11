class BondPosition < ApplicationRecord
  # Raised when an update is attempted on a position that is already settled.
  # Checked under the row lock in update_with_purchase_entry! so a settlement
  # that commits after the controller's pre-check still cannot be overwritten.
  class SettledLotError < StandardError; end

  attr_accessor :_preserve_coupon_frequency

  belongs_to :account
  belongs_to :entry, optional: true

  SUBTYPES = {
    "zero_coupon" => { short: "Zero-Coupon", long: "Zero-Coupon Bill" },
    "fixed_coupon" => { short: "Fixed", long: "Fixed Coupon Bond" },
    "inflation_linked" => { short: "ILB", long: "Inflation-Linked Bond" },
    "savings" => { short: "Savings", long: "Savings Bond" },
    "other" => { short: "Other", long: "Other Bond" }
  }.freeze

  LEGACY_SUBTYPE_ALIASES = {
    "eod" => "inflation_linked",
    "rod" => "inflation_linked",
    "other_bond" => "other"
  }.freeze

  INFLATION_LINKED_SUBTYPES = %w[inflation_linked].freeze

  PRODUCT_DEFAULTS = {
    "us_t_bill_4w" => {
      subtype: "zero_coupon",
      term_months: 1,
      term_days: 28,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    },
    "us_t_bill_52w" => {
      subtype: "zero_coupon",
      term_months: 12,
      term_days: 364,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    },
    "us_t_note_2y" => {
      subtype: "fixed_coupon",
      term_months: 24,
      rate_type: "fixed",
      coupon_frequency: "semi_annual"
    },
    "us_t_note_10y" => {
      subtype: "fixed_coupon",
      term_months: 120,
      rate_type: "fixed",
      coupon_frequency: "semi_annual"
    },
    "us_tips_10y" => {
      subtype: "inflation_linked",
      term_months: 120,
      rate_type: "variable",
      coupon_frequency: "semi_annual",
      cpi_lag_months: 3
    },
    "us_i_bond" => {
      subtype: "inflation_linked",
      # I bonds earn interest for 30 years; they can be cashed in after one.
      term_months: 360,
      rate_type: "variable",
      coupon_frequency: "at_maturity",
      cpi_lag_months: 6
    },
    "es_letra_3m" => {
      subtype: "zero_coupon",
      term_months: 3,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    },
    "es_letra_6m" => {
      subtype: "zero_coupon",
      term_months: 6,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    },
    "es_letra_12m" => {
      subtype: "zero_coupon",
      term_months: 12,
      rate_type: "fixed",
      coupon_frequency: "at_maturity"
    },
    "pl_eod" => {
      subtype: "inflation_linked",
      term_months: 120,
      rate_type: "variable",
      coupon_frequency: "at_maturity",
      cpi_lag_months: 2
    },
    "pl_rod" => {
      subtype: "inflation_linked",
      term_months: 144,
      rate_type: "variable",
      coupon_frequency: "at_maturity",
      cpi_lag_months: 2
    }
  }.freeze

  PRODUCT_LABELS = {
    "us_t_bill_4w" => "US T-Bill (4 weeks)",
    "us_t_bill_52w" => "US T-Bill (52 weeks)",
    "us_t_note_2y" => "US T-Note (2 years)",
    "us_t_note_10y" => "US T-Note (10 years)",
    "us_tips_10y" => "US TIPS (10 years)",
    "us_i_bond" => "US I Bond",
    "es_letra_3m" => "ES Letra del Tesoro (3 months)",
    "es_letra_6m" => "ES Letra del Tesoro (6 months)",
    "es_letra_12m" => "ES Letra del Tesoro (12 months)",
    "pl_eod" => "PL EOD (10 years)",
    "pl_rod" => "PL ROD (12 years)"
  }.freeze

  RATE_TYPES = %w[fixed variable].freeze
  COUPON_FREQUENCIES = %w[monthly quarterly semi_annual annual at_maturity].freeze

  TAX_STRATEGIES = %w[standard reduced exempt].freeze
  # Poland withholds capital gains tax (Belka) when retail treasury bonds are
  # redeemed. Other markets do not withhold at maturity, so other products
  # default to no withholding.
  PL_WITHHOLDING_TAX_RATE_PERCENT = 19

  scope :open, -> { where(closed_on: nil) }

  def self.long_subtype_label_for(subtype)
    return nil if subtype.nil?

    subtype = LEGACY_SUBTYPE_ALIASES.fetch(subtype.to_s, subtype.to_s)
    I18n.t("bond_positions.subtypes.#{subtype}", default: SUBTYPES.dig(subtype, :long))
  end

  def self.product_options_for_select
    PRODUCT_DEFAULTS.keys.map do |code|
      [ I18n.t("bond_positions.products.#{code}", default: PRODUCT_LABELS.fetch(code, code.humanize)), code ]
    end
  end

  def self.needs_rate_review(scope = all)
    with_inflation_lookup_cache do
      unresolved_ids = []
      scoped_relation = scope.open.where(subtype: INFLATION_LINKED_SUBTYPES)
      scoped_relation.includes(:account).find_in_batches(batch_size: 200) do |batch|
        batch.each do |lot|
          review_on = [ Date.current, lot.maturity_date ].compact.min
          unresolved_ids << lot.id unless lot.rate_review_complete?(on: review_on)
        end
      end

      ids = unresolved_ids.uniq
      ids.empty? ? scope.none : scope.open.where(id: ids)
    end
  end

  def self.with_inflation_lookup_cache
    previous_cache = Thread.current[:bond_inflation_record_cache]
    Thread.current[:bond_inflation_record_cache] = {}
    yield
  ensure
    Thread.current[:bond_inflation_record_cache] = previous_cache
  end

  before_validation :normalize_legacy_subtype
  before_validation :normalize_subtype_from_product
  before_validation :apply_product_defaults
  before_validation :apply_inflation_linked_defaults
  before_validation :follow_purchase_date_with_hidden_issue_date
  before_validation :assign_maturity_date_from_term
  before_validation :derive_amount_from_units
  before_validation :normalize_tax_settings
  before_validation :clear_rate_review_flag

  after_commit :settle_if_already_matured!, on: %i[create update], if: :should_settle_if_already_matured?

  validates :purchased_on, :amount, :subtype, presence: true
  validates :amount, numericality: { greater_than: 0 }
  validates :term_months, presence: true
  validates :term_months, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :interest_rate, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :first_period_rate, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :inflation_margin, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :inflation_rate_assumption, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :early_redemption_fee, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :units, numericality: { greater_than: 0 }, allow_nil: true
  validates :nominal_per_unit, numericality: { greater_than: 0 }, allow_nil: true
  validates :cpi_lag_months, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, allow_nil: true
  validates :subtype, inclusion: { in: SUBTYPES.keys }
  validates :product_code, inclusion: { in: PRODUCT_DEFAULTS.keys }, allow_blank: true
  validates :rate_type, :coupon_frequency, presence: true
  validates :rate_type, inclusion: { in: RATE_TYPES }, allow_nil: true
  validates :coupon_frequency, inclusion: { in: COUPON_FREQUENCIES }, allow_nil: true
  validates :tax_strategy, inclusion: { in: TAX_STRATEGIES }
  validates :tax_rate, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }, allow_nil: true
  validates :entry_id, uniqueness: true, allow_nil: true
  validate :validate_issue_date_not_after_purchased_on
  validate :validate_maturity_date_not_before_purchased_on

  with_options if: :inflation_linked? do
    validates :issue_date, presence: true
    validates :units, presence: true
    validates :nominal_per_unit, presence: true
    validates :first_period_rate, presence: true, if: -> { needs_first_period_rate? && !requires_rate_review? }
    validates :inflation_margin, presence: true, unless: :requires_rate_review?
    validates :cpi_lag_months, presence: true
    validates :inflation_rate_assumption, presence: true, unless: :requires_rate_review?
  end

  with_options unless: :inflation_linked? do
    validates :interest_rate, presence: true, unless: -> { requires_rate_review? || inflation_linked_selection? }
  end

  def open?
    closed_on.blank?
  end

  def matured?(on: Date.current)
    maturity_date.present? && on >= maturity_date
  end

  def inflation_linked?
    canonical_subtype.in?(INFLATION_LINKED_SUBTYPES)
  end

  def inflation_linked_selection?
    return true if inflation_linked?

    preset_subtype = PRODUCT_DEFAULTS.dig(product_code, :subtype)
    preset_subtype == "inflation_linked"
  end

  def in_first_rate_period?(on: Date.current)
    return false if purchased_on.blank?

    period_base = issue_date.presence || purchased_on
    on < period_base + 1.year
  end

  def current_cpi_reference_on(on: Date.current)
    return nil unless inflation_linked?

    rate_period_start = current_rate_period_start(on:)
    return nil if rate_period_start.blank?

    rate_period_start.beginning_of_month - cpi_lag_months.to_i.months
  end

  def needs_first_period_rate?(on: purchased_on || Date.current)
    inflation_linked? && in_first_rate_period?(on:)
  end

  # A position counts toward the account's holdings from its purchase date until
  # (but not including) the day it settles, when its value moves to cash.
  def held_on?(date)
    return false if purchased_on.nil? || date < purchased_on
    return false if closed_on.present? && date >= closed_on

    true
  end

  def estimated_current_value(on: Date.current)
    principal = cashflow_principal
    return principal if principal.zero? || purchased_on.blank?

    period_end = [ on, maturity_date ].compact.min
    return principal if period_end.blank? || period_end <= purchased_on

    issue_base = anniversary_issue_base
    accrual_months = accrual_period_months
    checkpoints = accrual_checkpoints(principal, issue_base)
    # Resume from the last full accrual period ending on or before period_end.
    # The loop's state at a period boundary does not depend on `on`, so a
    # balance sync valuing the bond for each day does not replay every period
    # from the purchase date.
    start = checkpoints[(checkpoints.bsearch_index { |checkpoint| checkpoint[:cursor] > period_end } || checkpoints.size) - 1]
    cursor, value, unpaid_coupon_accrual, accrual_idx, anniversary_idx =
      start.values_at(:cursor, :value, :unpaid_coupon_accrual, :accrual_idx, :anniversary_idx)

    while cursor < period_end
      # Advance the period indices forward from where we left off rather than
      # rescanning from issue_base each iteration (keeps the loop O(n), not O(n^2)).
      accrual_idx = accrual_periods_elapsed(cursor:, issue_base:, from: accrual_idx)
      anniversary_idx = anniversary_periods_elapsed(cursor:, issue_base:, from: anniversary_idx)

      next_accrual_boundary = issue_base + ((accrual_idx + 1) * accrual_months).months
      next_anniversary = issue_base + anniversary_idx.years
      anniversary_start = issue_base + (anniversary_idx - 1).years

      next_cursor = [ next_accrual_boundary, period_end ].min
      days_in_step = [ (next_cursor - cursor).to_i, 0 ].max
      break if days_in_step.zero?

      annual_rate_decimal = annual_rate_for(on: cursor)
      break if annual_rate_decimal.blank?

      days_in_year = [ (next_anniversary - anniversary_start).to_i, 1 ].max
      interest_earned = value * annual_rate_decimal * (days_in_step.to_d / days_in_year)
      if coupon_reinvested?
        value += interest_earned
      else
        # Periodic coupons are retained in the bond's value (simple interest)
        # rather than zeroed at each coupon date. Zeroing would drop the paid
        # coupon from holdings, returns, and settlement with no offsetting cash
        # entry, silently losing the money. No coupon cash entry is booked on
        # the coupon date; the coupon is paid out with the settlement.
        unpaid_coupon_accrual += interest_earned
      end

      cursor = next_cursor
      if cursor == next_accrual_boundary && cursor > checkpoints.last[:cursor]
        checkpoints << { cursor:, value:, unpaid_coupon_accrual:, accrual_idx:, anniversary_idx: }
      end
    end

    value + unpaid_coupon_accrual
  end

  def current_value_money(on: Date.current)
    Money.new(estimated_current_value(on:), account.currency)
  end

  # Accrued return against principal, for the holdings list.
  def trend(on: Date.current)
    Trend.new(current: current_value_money(on:), previous: Money.new(amount, account.currency))
  end

  # Share of the account's total value, as a percentage.
  def weight(on: Date.current)
    return 0 if account.balance.zero?

    current_value_money(on:).amount / account.balance * 100
  end

  def total_return_amount(on: Date.current)
    estimated_current_value(on:) - amount.to_d
  end

  def total_return_percent(on: Date.current)
    principal = amount.to_d
    return 0 if principal.zero?

    (total_return_amount(on:) / principal) * 100
  end

  def projected_total_return_amount
    maturity = maturity_date || (purchased_on + term_months.to_i.months if term_months.present?)
    return 0.to_d if maturity.blank?

    estimated_current_value(on: maturity) - amount.to_d
  end

  def projected_total_return_percent
    principal = amount.to_d
    return 0 if principal.zero?

    (projected_total_return_amount / principal) * 100
  end

  def coupon_amount_per_period(on: Date.current)
    return nil if coupon_frequency.blank? || coupon_frequency == "at_maturity"

    periods = {
      "monthly" => 12,
      "quarterly" => 4,
      "semi_annual" => 2,
      "annual" => 1
    }
    per_year = periods[coupon_frequency]
    return nil if per_year.blank?

    annual_rate_decimal = if inflation_linked?
      annual_rate_for(on:)
    else
      interest_rate&.to_d&./(100)
    end
    return nil if annual_rate_decimal.blank?

    Money.new((cashflow_principal * annual_rate_decimal / per_year).round(4), account.currency)
  end

  def create_purchase_entry!(auto_purchased: false, requires_rate_review: false)
    raise ArgumentError, "BondPosition must be persisted before creating purchase entry" unless persisted?

    with_lock do
      return entry if entry.present?

      ActiveRecord::Base.transaction do
        created_entry = account.entries.create!(
          date: purchased_on,
          name: I18n.t("bond_positions.activity.purchase_name", subtype: subtype_label),
          amount: amount,
          currency: account.currency,
          entryable: Transaction.new(
            kind: :funds_movement,
            extra: purchase_entry_extra(auto_purchased:, requires_rate_review:)
          )
        )

        created_entry.lock_saved_attributes!
        created_entry.mark_user_modified!

        update!(entry: created_entry)
        created_entry
      end
    end
  end

  # Holds the account's row lock from the eligibility check until the purchase
  # commits. Linking a provider (AccountProvider) and changing the account's
  # currency take the same lock, so neither can slip in between.
  def save_with_purchase_entry!
    ActiveRecord::Base.transaction do
      account.lock!
      unless account.supports_bond_positions?
        errors.add(:base, I18n.t("bond_positions.unsupported_account"))
        raise ActiveRecord::RecordInvalid, self
      end

      save!
      create_purchase_entry!
    end
  end

  def update_purchase_entry!
    return unless entry

    existing_extra = (entry.entryable&.extra || {}).except("bond_requires_rate_review")
    # Keep a name the user gave the purchase; refresh only the generated one.
    previous_subtype = subtype_before_last_save || subtype
    generated_name = I18n.t("bond_positions.activity.purchase_name", subtype: self.class.long_subtype_label_for(previous_subtype) || "Bond")
    entry.bond_position_write = true
    entry.update!(
      date: purchased_on,
      name: entry.name == generated_name ? I18n.t("bond_positions.activity.purchase_name", subtype: subtype_label) : entry.name,
      amount: amount,
      entryable_attributes: {
        id: entry.entryable_id,
        extra: existing_extra.merge(purchase_entry_extra(requires_rate_review: requires_rate_review?))
      }
    )
    entry.lock_saved_attributes!
    entry.mark_user_modified!
  end

  def update_with_purchase_entry!(attributes)
    with_lock do
      # Enforce the settled invariant under the row lock, not just in the
      # controller: a concurrent settlement could commit between the controller's
      # pre-check and acquiring this lock, so re-read closed_on while locked.
      raise SettledLotError, "Cannot modify a settled bond position" if closed_on.present?

      ActiveRecord::Base.transaction do
        update!(attributes)
        update_purchase_entry!
      end
    end
  end

  def destroy_with_purchase_entry!
    with_lock do
      raise SettledLotError, "Cannot delete a settled bond position" if closed_on.present?

      purchase_entry = entry

      destroy!
      purchase_entry.destroy! if purchase_entry && !purchase_entry.destroyed?
    end
  end

  def current_rate_percent(on: Date.current)
    annual_rate_for(on:)&.*(100)
  end

  def current_inflation_component_percent(on: Date.current)
    return nil unless inflation_linked?

    rate_context_for(on:)[:inflation_component_percent]
  end

  def current_inflation_source(on: Date.current)
    return nil unless inflation_linked?

    source = rate_context_for(on:)[:inflation_source]
    source == "first_period" ? nil : source
  end

  def current_margin_percent(on: Date.current)
    return nil unless inflation_linked?

    rate_context_for(on:)[:margin_component_percent]
  end

  def current_inflation_indicator_id
    nil
  end

  # The strategy settlement applies: a tax-sheltered account overrides the
  # position's own setting, which is kept for when the account is taxable.
  def effective_tax_strategy
    account_tax_sheltered? ? "exempt" : tax_strategy
  end

  def settlement_tax_rate_percent
    return 0.to_d if effective_tax_strategy == "exempt"

    rate = tax_rate.presence || default_tax_rate_percent
    rate.to_d
  end

  def settle_if_matured!(on: Date.current)
    settlement_date_for_sync = nil

    # Lock the row to prevent concurrent settlements. Use `next` (not `return`)
    # to exit the block: it keeps the control flow local to `with_lock`'s
    # transaction and makes the intent explicit. (On Rails 8.1 a non-local
    # `return` from a transaction commits rather than rolling back, so this is a
    # clarity/robustness choice, not a correctness fix.)
    settled = with_lock do
      next false unless auto_close_on_maturity?
      next false unless open?
      next false unless matured?(on:)

      settlement_date = [ on, maturity_date ].compact.min

      # Abort if any rate period cannot be resolved — prevents closing with a wrong value.
      unless rates_resolvable_through?(date: settlement_date)
        update_column(:requires_rate_review, true)
        next false
      end

      gross_value = estimated_current_value(on: settlement_date)
      gain = [ gross_value - amount.to_d, 0.to_d ].max
      tax_withheld_amount = (gain * settlement_tax_rate_percent / 100).round(4)
      net_value = (gross_value - tax_withheld_amount).round(4)

      ActiveRecord::Base.transaction do
        create_settlement_entry!(settlement_date:, net_value:, tax_withheld_amount:, gross_value:)
        update!(
          closed_on: settlement_date,
          settlement_amount: net_value,
          tax_withheld: tax_withheld_amount
        )
        create_reinvestment_lot!(settlement_date:, net_value:) if should_auto_buy_new_issue?(net_value:)
      end
      settlement_date_for_sync = settlement_date

      Rails.logger.info(
        "[BondSettlement] Settled bond_position_id=#{id} account_id=#{account.id}"
      )
      true
    end

    account.sync_later(window_start_date: settlement_date_for_sync) if settled
    settled
  end

  def capitalization_history(on: Date.current)
    principal = cashflow_principal
    return [] if principal.zero? || purchased_on.blank?

    history_end = [ on, maturity_date, closed_on ].compact.min
    return [] if history_end.blank? || history_end <= purchased_on

    events = []
    period_number = 1
    opening_balance = principal
    cursor = purchased_on
    issue_base = anniversary_issue_base
    accrual_months = accrual_period_months
    accrual_idx = accrual_periods_elapsed(cursor:, issue_base:)
    anniversary_idx = anniversary_periods_elapsed(cursor:, issue_base:)

    while cursor < history_end
      accrual_idx = accrual_periods_elapsed(cursor:, issue_base:, from: accrual_idx)
      anniversary_idx = anniversary_periods_elapsed(cursor:, issue_base:, from: anniversary_idx)

      next_accrual_boundary = issue_base + ((accrual_idx + 1) * accrual_months).months
      next_anniversary = issue_base + anniversary_idx.years
      anniversary_start = issue_base + (anniversary_idx - 1).years

      next_cursor = [ next_accrual_boundary, history_end ].min
      days_in_step = [ (next_cursor - cursor).to_i, 0 ].max
      break if days_in_step.zero?

      rate_context = rate_context_for(on: cursor)
      annual_rate_decimal = rate_context[:annual_rate_decimal]
      break if annual_rate_decimal.blank?

      days_in_year = [ (next_anniversary - anniversary_start).to_i, 1 ].max
      # Cut short when it starts after its accrual period begins (an issue date
      # before purchase) or ends before the period does (today, or maturity).
      partial_period = cursor != issue_base + (accrual_idx * accrual_months).months || next_cursor != next_accrual_boundary
      interest_earned = opening_balance * annual_rate_decimal * (days_in_step.to_d / days_in_year)

      closing_balance = coupon_reinvested? ? opening_balance + interest_earned : opening_balance

      events << {
        period_number: period_number,
        start_on: cursor,
        end_on: next_cursor,
        annual_rate_percent: annual_rate_decimal * 100,
        inflation_component_percent: rate_context[:inflation_component_percent],
        margin_component_percent: rate_context[:margin_component_percent],
        inflation_source: rate_context[:inflation_source],
        inflation_reference_on: rate_context[:inflation_reference_on],
        inflation_indicator_id: rate_context[:inflation_indicator_id],
        opening_balance: opening_balance,
        interest_earned: interest_earned,
        closing_balance: closing_balance,
        partial_period: partial_period,
        capitalized: coupon_reinvested? && !partial_period
      }

      opening_balance = closing_balance
      cursor = next_cursor
      period_number += 1
    end

    events
  end

  # Reads the account-level tax wrapper. Gains inside any non-taxable wrapper
  # (Roth IRA, ISA, IKE, traditional IRA, IKZE, HSA, etc.) are not taxed when a
  # bond matures, so settlement withholds nothing.
  def account_tax_sheltered?
    accountable = account&.accountable
    return false unless accountable.respond_to?(:tax_treatment)

    treatment = accountable.tax_treatment.to_s
    treatment.present? && treatment != "taxable"
  end

  def rate_review_complete?(on: Date.current)
    rates_present_for_review?(on:) && rates_resolvable_through?(date: on)
  end

  private
    def coupon_reinvested?
      coupon_frequency.to_s == "at_maturity"
    end

    def rate_context_for(on:)
      if inflation_linked?
        inflation_linked_rate_context(on:)
      else
        annual_rate = interest_rate.presence
        {
          annual_rate_decimal: annual_rate&.to_d&./(100),
          inflation_component_percent: nil,
          margin_component_percent: nil,
          inflation_source: nil,
          inflation_reference_on: nil,
          inflation_indicator_id: nil
        }
      end
    end

    def annual_rate_for(on:)
      rate_context_for(on:)[:annual_rate_decimal]
    end

    def anniversary_issue_base
      (inflation_linked? && issue_date.present?) ? issue_date : purchased_on
    end

    def current_rate_period_start(on:)
      return nil if purchased_on.blank?

      issue_base = anniversary_issue_base
      years_since = 0
      years_since += 1 while issue_base + (years_since + 1).years <= on
      issue_base + years_since.years
    end

    # Returns [next_anniversary, anniversary_start] for the period containing cursor.
    def anniversary_boundaries(cursor:, issue_base:)
      years_since = anniversary_periods_elapsed(cursor:, issue_base:)
      [ issue_base + years_since.years, issue_base + (years_since - 1).years ]
    end

    # Number of whole years from issue_base strictly before cursor. Extracted so
    # callers iterating forward can advance incrementally instead of rescanning
    # from issue_base each period (which made the accrual loops O(n^2)).
    def anniversary_periods_elapsed(cursor:, issue_base:, from: 0)
      years_since = from
      years_since += 1 while issue_base + years_since.years <= cursor
      years_since
    end

    # Returns [next_accrual_boundary, accrual_start] for the period containing cursor.
    def accrual_boundaries(cursor:, issue_base:)
      months = accrual_period_months
      periods_since = accrual_periods_elapsed(cursor:, issue_base:)
      [ issue_base + ((periods_since + 1) * months).months, issue_base + (periods_since * months).months ]
    end

    # Number of whole accrual periods from issue_base at/before cursor. `from`
    # lets a forward iterator resume the scan instead of restarting at 0.
    def accrual_periods_elapsed(cursor:, issue_base:, from: 0)
      months = accrual_period_months
      periods_since = from
      periods_since += 1 while issue_base + ((periods_since + 1) * months).months <= cursor
      periods_since
    end

    def accrual_period_months
      {
        "monthly" => 1,
        "quarterly" => 3,
        "semi_annual" => 6,
        "annual" => 12,
        "at_maturity" => 12
      }.fetch(coupon_frequency.to_s, 12)
    end

    def inflation_linked_rate_context(on:)
      if purchased_on.blank?
        return {
          annual_rate_decimal: nil,
          inflation_component_percent: nil,
          margin_component_percent: nil,
          inflation_source: nil,
          inflation_reference_on: nil,
          inflation_indicator_id: nil
        }
      end

      rate_period_start = current_rate_period_start(on:)
      return { annual_rate_decimal: nil } if rate_period_start.blank?

      if needs_first_period_rate?(on: rate_period_start)
        {
          annual_rate_decimal: first_period_rate&.to_d&./(100),
          inflation_component_percent: nil,
          margin_component_percent: nil,
          inflation_source: "first_period",
          inflation_reference_on: nil,
          inflation_indicator_id: nil
        }
      else
        inflation_snapshot = inflation_snapshot_for(on: rate_period_start)
        inflation_component = inflation_snapshot[:inflation_component_percent]
        margin_component = inflation_margin&.to_d

        # Cannot compute rate without inflation component or margin — do not coerce nil values to 0.
        return { annual_rate_decimal: nil } if inflation_component.nil? || margin_component.nil?

        raw_rate = (inflation_component + margin_component) / 100
        # Apply 0% floor only for products where deflation protection applies (e.g. Polish treasury bonds).
        annual_rate = deflation_floor_applies? ? [ raw_rate, 0.to_d ].max : raw_rate

        {
          annual_rate_decimal: annual_rate,
          inflation_component_percent: inflation_component,
          margin_component_percent: margin_component,
          inflation_source: inflation_snapshot[:source],
          inflation_reference_on: inflation_snapshot[:reference_on],
          inflation_indicator_id: inflation_snapshot[:indicator_id]
        }
      end
    end

    def inflation_snapshot_for(on:)
      {
        inflation_component_percent: inflation_rate_assumption&.to_d,
        source: inflation_rate_assumption.present? ? "manual" : nil,
        reference_on: nil,
        indicator_id: nil
      }
    end

    # Accrual state at each full period boundary reached so far, starting at
    # the purchase date. Rebuilt whenever an attribute changes.
    def accrual_checkpoints(principal, issue_base)
      key = attributes.hash
      return @accrual_checkpoints if @accrual_checkpoints_key == key

      @accrual_checkpoints_key = key
      @accrual_checkpoints = [ {
        cursor: purchased_on,
        value: principal,
        unpaid_coupon_accrual: 0.to_d,
        accrual_idx: accrual_periods_elapsed(cursor: purchased_on, issue_base:),
        anniversary_idx: anniversary_periods_elapsed(cursor: purchased_on, issue_base:)
      } ]
    end

    def normalize_legacy_subtype
      return if subtype.blank?

      mapped = LEGACY_SUBTYPE_ALIASES[subtype]
      return unless mapped

      self.product_code ||= (subtype == "eod" ? "pl_eod" : subtype == "rod" ? "pl_rod" : nil)
      self.subtype = mapped
    end

    def normalize_subtype_from_product
      return if product_code.blank?

      defaults = PRODUCT_DEFAULTS[product_code]
      return if defaults.blank?

      self.subtype = defaults[:subtype]
    end

    def apply_product_defaults
      return unless product_code.present?

      defaults = PRODUCT_DEFAULTS[product_code]
      return if defaults.blank?

      # Override all fields if product_code is freshly set (new record or changed),
      # but preserve if explicitly requested (e.g., during reinvestment)
      preserve_existing = _preserve_coupon_frequency
      is_product_new = !persisted? || product_code_changed?

      self.subtype = defaults[:subtype] if subtype.blank?
      self.term_months = defaults[:term_months] if defaults[:term_months].present? && (term_months.blank? || is_product_new)
      self.rate_type = defaults[:rate_type] if defaults[:rate_type].present? && (rate_type.blank? || is_product_new)
      self.coupon_frequency = defaults[:coupon_frequency] if defaults[:coupon_frequency].present? && (coupon_frequency.blank? || (is_product_new && !preserve_existing))
      self.cpi_lag_months = defaults[:cpi_lag_months] if defaults[:cpi_lag_months].present? && (cpi_lag_months.blank? || is_product_new)
      self.nominal_per_unit ||= 100
      self.issue_date = purchased_on if issue_date.blank?
    end

    # Runs for presets and custom subtypes alike.
    def follow_purchase_date_with_hidden_issue_date
      self.issue_date = purchased_on if issue_date_follows_purchase_date?
    end

    # The form only shows the issue date for inflation-linked positions. For
    # the others it was copied from the purchase date, so it moves with it,
    # and one entered for a previous inflation-linked product is dropped.
    def issue_date_follows_purchase_date?
      return false if inflation_linked?
      return true if persisted? && LEGACY_SUBTYPE_ALIASES.fetch(subtype_in_database.to_s, subtype_in_database.to_s).in?(INFLATION_LINKED_SUBTYPES)

      will_save_change_to_purchased_on? && issue_date == purchased_on_in_database
    end

    def apply_inflation_linked_defaults
      return unless product_code.blank? && inflation_linked_selection?

      self.rate_type ||= "variable"
      self.coupon_frequency ||= "annual"
    end

    def deflation_floor_applies?
      polish_product?
    end

    def polish_product?
      product_code.to_s.start_with?("pl_")
    end

    def default_tax_rate_percent(code = product_code)
      code.to_s.start_with?("pl_") ? PL_WITHHOLDING_TAX_RATE_PERCENT : 0
    end


    def create_settlement_entry!(settlement_date:, net_value:, tax_withheld_amount:, gross_value:)
      interest_amount = (gross_value - amount.to_d).round(4)

      settlement_entry = account.entries.create!(
        date: settlement_date,
        name: I18n.t("bond_positions.activity.maturity_settlement_name", subtype: subtype_label),
        notes: settlement_notes(
          purchase_amount: amount.to_d,
          interest_amount: interest_amount,
          tax_withheld_amount: tax_withheld_amount
        ),
        amount: -net_value,
        currency: account.currency,
        entryable: Transaction.new(
          kind: :funds_movement,
          extra: {
            "bond_lot_id" => id,
            "bond_lot_settlement" => true,
            "bond_subtype" => subtype,
            "bond_maturity_date" => maturity_date,
            "bond_settlement_gross" => gross_value,
            "bond_settlement_net" => net_value,
            "bond_settlement_tax_withheld" => tax_withheld_amount,
            "bond_settlement_tax_strategy" => effective_tax_strategy,
            "bond_settlement_tax_rate" => settlement_tax_rate_percent
          }
        )
      )

      settlement_entry.lock_saved_attributes!
      settlement_entry.mark_user_modified!
    end

    def create_reinvestment_lot!(settlement_date:, net_value:)
      nominal = nominal_per_unit.presence || 100
      replacement_units = inflation_linked? ? (net_value.to_d / nominal.to_d).floor : nil
      replacement_amount = if inflation_linked?
        replacement_units.to_d * nominal.to_d
      else
        net_value.to_d
      end

      return if replacement_amount <= 0

      replacement_lot = account.bond_positions.new(
        purchased_on: settlement_date,
        issue_date: inflation_linked? ? settlement_date : nil,
        amount: replacement_amount,
        product_code: product_code,
        term_months: term_months,
        units: replacement_units,
        nominal_per_unit: inflation_linked? ? nominal : nil,
        subtype: subtype,
        interest_rate: inflation_linked? ? nil : interest_rate,
        rate_type: inflation_linked? ? nil : rate_type,
        coupon_frequency: coupon_frequency,
        first_period_rate: nil,
        inflation_margin: nil,
        inflation_rate_assumption: inflation_rate_assumption,
        cpi_lag_months: cpi_lag_months,
        auto_close_on_maturity: auto_close_on_maturity,
        early_redemption_fee: early_redemption_fee,
        tax_strategy: tax_strategy,
        tax_rate: tax_rate,
        requires_rate_review: true
      )
      replacement_lot._preserve_coupon_frequency = true
      replacement_lot.save!
      replacement_lot.create_purchase_entry!(auto_purchased: true, requires_rate_review: true)
    end

    def subtype_label
      self.class.long_subtype_label_for(canonical_subtype) || "Bond"
    end

    def canonical_subtype
      LEGACY_SUBTYPE_ALIASES.fetch(subtype.to_s, subtype)
    end

    def purchase_entry_extra(auto_purchased: false, requires_rate_review: false)
      {
        "bond_lot_id" => id,
        "bond_subtype" => subtype,
        "bond_term_months" => term_months,
        "bond_interest_rate" => interest_rate
      }.tap do |extra|
        extra["bond_auto_purchased"] = true if auto_purchased
        extra["bond_requires_rate_review"] = true if requires_rate_review
      end
    end

    def settlement_notes(purchase_amount:, interest_amount:, tax_withheld_amount:)
      formatted_purchase_amount = Money.new(purchase_amount, account.currency).format
      formatted_interest_amount = Money.new(interest_amount, account.currency).format

      if tax_withheld_amount.to_d.positive?
        I18n.t(
          "bond_positions.activity.maturity_settlement_notes_with_tax",
          purchase_amount: formatted_purchase_amount,
          interest_amount: formatted_interest_amount,
          tax_withheld_amount: Money.new(tax_withheld_amount, account.currency).format
        )
      else
        I18n.t(
          "bond_positions.activity.maturity_settlement_notes_without_tax",
          purchase_amount: formatted_purchase_amount,
          interest_amount: formatted_interest_amount
        )
      end
    end

    # Units are only entered for inflation-linked bonds; others are valued
    # from the amount paid, even if units remain from a previous product.
    def cashflow_principal
      if inflation_linked? && units.present? && nominal_per_unit.present?
        units.to_d * nominal_per_unit.to_d
      else
        amount.to_d
      end
    end

    def derive_amount_from_units
      return if units.blank? || nominal_per_unit.blank?

      expected = units.to_d * nominal_per_unit.to_d
      self.amount = expected if amount.blank? || inflation_linked?
    end

    def normalize_tax_settings
      self.tax_strategy = "standard" if tax_strategy.blank?
      # The form resubmits the stored rate, so a rate still at the old
      # product's default follows the product; one the user set differently
      # is kept.
      if persisted? && will_save_change_to_product_code? && tax_rate.present? &&
          tax_rate.to_d == default_tax_rate_percent(product_code_in_database).to_d
        self.tax_rate = default_tax_rate_percent
      end
      self.tax_rate = if tax_strategy == "exempt"
        0
      else
        tax_rate.presence || default_tax_rate_percent
      end
    end

    def clear_rate_review_flag
      return unless requires_rate_review?

      review_date = [ Date.current, maturity_date ].compact.min
      self.requires_rate_review = false if review_date.present? && rate_review_complete?(on: review_date)
    end

    def rates_present_for_review?(on: purchased_on || Date.current)
      if inflation_linked?
        (!needs_first_period_rate?(on:) || first_period_rate.present?) && inflation_margin.present?
      else
        interest_rate.present?
      end
    end

    def validate_issue_date_not_after_purchased_on
      return if issue_date.blank? || purchased_on.blank?
      errors.add(:issue_date, "cannot be after purchase date") if issue_date > purchased_on
    end

    def validate_maturity_date_not_before_purchased_on
      return if purchased_on.blank? || maturity_date.blank?
      errors.add(:maturity_date, "must be on or after purchase date") if maturity_date < purchased_on
    end

    def assign_maturity_date_from_term
      return if term_months.blank?
      base_date = (issue_date.present? && (purchased_on.blank? || issue_date < purchased_on)) ? issue_date : purchased_on
      return if base_date.blank?

      return unless maturity_date.blank? || will_save_change_to_term_months? || will_save_change_to_issue_date? ||
        will_save_change_to_purchased_on? || will_save_change_to_product_code?

      self.maturity_date = preset_term_days ? base_date + preset_term_days.days : base_date + term_months.months
    end

    # Week-based bills mature after an exact number of days, which a month
    # count can't express. term_months stays the rounded value shown in the form.
    def preset_term_days
      defaults = PRODUCT_DEFAULTS[product_code.to_s]
      return nil unless defaults && defaults[:term_days] && term_months == defaults[:term_months]

      defaults[:term_days]
    end

    def should_settle_if_already_matured?
      open? && auto_close_on_maturity? && maturity_date.present? && maturity_date <= Date.current && entry_id.present?
    end

    # Runs after the position (and its purchase) committed, so a failure here
    # must not surface as a failed save. The daily job retries the settlement.
    def settle_if_already_matured!
      settle_if_matured!(on: Date.current)
    rescue StandardError => e
      Rails.logger.error("[BondSettlement] Settlement after save failed for bond_position_id=#{id}: #{e.class}: #{e.message}")
      DebugLogEntry.capture(
        category: "bond_settlement",
        level: "error",
        message: "Settling a matured bond after save failed: #{e.class}: #{e.message}",
        source: "BondPosition#settle_if_already_matured!",
        account: account,
        metadata: { bond_position_id: id }
      )
    end

    # Rolls a matured inflation-linked position into a new issue when the account
    # opts in, as long as the proceeds cover at least one whole unit.
    def should_auto_buy_new_issue?(net_value:)
      return false unless account&.accountable.try(:auto_buy_new_bond_issues?)
      return false unless inflation_linked?

      nominal = nominal_per_unit.presence || 100
      (net_value.to_d / nominal.to_d).floor.positive?
    end

    # Returns false if any annual rate period between purchased_on and date cannot be resolved.
    # Used by settlement and rate-review logic to identify positions with unresolvable rates.
    def rates_resolvable_through?(date:)
      return true unless purchased_on.present?

      issue_base = anniversary_issue_base
      cursor = purchased_on

      while cursor < date
        return false if annual_rate_for(on: cursor).blank?

        next_anniversary, _ = anniversary_boundaries(cursor:, issue_base:)
        cursor = [ next_anniversary, date ].min
      end

      true
    end
    public :rates_resolvable_through?
end
