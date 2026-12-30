# Something a retirement plan spends or receives over a span of calendar years.
# The simulation reads these as RetirementPlan::Simulation::Stream.
#
# expense: recurring spending, drawn from the portfolio once retired.
# income:  a pension or similar, set against that spending once retired.
# one_off: a single amount out of the portfolio in its start year.
class RetirementPlan::Stream < ApplicationRecord
  KINDS = %w[expense income one_off].freeze
  SOURCES = %w[seeded_living_costs seeded_loan manual].freeze

  belongs_to :retirement_plan
  # The loan a seeded repayment came from. Kept when the account goes: the
  # user may have edited the stream since.
  belongs_to :account, optional: true

  before_validation :default_currency, on: :create
  before_validation :value_amount_today, if: -> { will_save_change_to_annual_amount? || will_save_change_to_indexed? || one_off_paid_now? }
  before_validation :date_one_off, if: :one_off_paid_now?
  before_validation :drop_one_off_end_year, if: -> { kind == "one_off" }
  # The seeded living-costs line becomes the user's own figure once they set
  # its amount, and from then on the FI number reads it (see
  # RetirementPlan#living_costs_line).
  before_update :mark_amount_set_by_user, if: -> { source == "seeded_living_costs" && will_save_change_to_annual_amount? }

  validates :name, presence: true
  validates :currency, presence: true
  validates :kind, inclusion: { in: KINDS }
  validates :source, inclusion: { in: SOURCES }
  validates :annual_amount, numericality: { greater_than: 0 }
  validates :start_year, :end_year, numericality: { only_integer: true }, allow_nil: true
  validates :valued_on, presence: true
  validate :ends_no_earlier_than_it_starts
  # Only when the account changes: a form resubmits the account a stream
  # already holds, and a loan that has since stopped being shared must not
  # block an edit of its seeded repayment.
  validate :account_is_in_the_users_finances, if: :will_save_change_to_account_id?

  # The amount in `currency` at the rate on `date`. Raises
  # Money::ConversionError when there is no rate. A seeded stream is today's
  # spending, which the contribution already nets before retirement; one the
  # user has given another type counts as their own line until it is an
  # expense again.
  def to_simulation_stream(currency:, date:)
    amount = Money.new(annual_amount, self.currency).exchange_to(currency, date: date).amount
    RetirementPlan::Simulation::Stream.new(kind:, annual_amount: amount, start_year:, end_year:, indexed:,
                                           valued_on:, seeded: source != "manual" && kind == "expense")
  end

  private
    # The family's currency when the stream is entered, the same default a
    # Goal or Budget takes.
    def default_currency
      self.currency ||= retirement_plan&.user&.family&.currency
    end

    # An amount is entered in the money of the day it is entered or changed
    # on, so a new or changed amount is valued today unless the caller names
    # the date, as seeding does. So is one newly marked indexed: until then it
    # was a fixed nominal figure, and a one-off newly left without a year,
    # which is paid now. Any other edit keeps the date.
    def value_amount_today
      self.valued_on = Date.current unless will_save_change_to_valued_on?
    end

    # A one-off entered without a year, or left without one by an edit, is
    # paid in the year it is valued in: the day of that save, or the date the
    # caller names. The year is stored, so the one-off stays in it. A new
    # stream always sets its kind, so creating one counts as the kind changing.
    def one_off_paid_now?
      kind == "one_off" && start_year.nil? && (will_save_change_to_start_year? || will_save_change_to_kind?)
    end

    def date_one_off
      self.start_year = valued_on&.year
    end

    # A one-off is paid once, in its start year, so it keeps no To year.
    def drop_one_off_end_year
      self.end_year = nil
    end

    def mark_amount_set_by_user
      self.amount_set_by_user = true
    end

    def ends_no_earlier_than_it_starts
      return if start_year.blank? || end_year.blank? || end_year >= start_year

      errors.add(:end_year, :greater_than_or_equal_to, count: start_year)
    end

    # As RetirementPlan::FundingAccount, so a stream can never point at
    # another member's unshared account or another family's. Not limited to
    # funding types: a seeded repayment points at its loan.
    def account_is_in_the_users_finances
      return if account.nil? || retirement_plan.nil?
      return if retirement_plan.user.family.accounts.included_in_finances_for(retirement_plan.user).exists?(id: account.id)

      errors.add(:account, :invalid)
    end
end
