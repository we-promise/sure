# A user's retirement plan: the settings behind the FIRE figures.
#
# Per user, not per family: the figures a plan drives are built from the
# accounts its user can see (see #projection), so a family-level plan would
# project a different set of accounts for each member who opened it.
class RetirementPlan < ApplicationRecord
  belongs_to :user
  has_many :streams, class_name: "RetirementPlan::Stream", dependent: :destroy
  has_many :funding_links, class_name: "RetirementPlan::FundingAccount", dependent: :destroy

  validates :safe_withdrawal_rate, presence: true,
                                   numericality: { greater_than: 0, less_than_or_equal_to: 1 }
  validates :expected_annual_return, presence: true,
                                     numericality: { greater_than: -1, less_than_or_equal_to: 1 }
  # Blank means "derive it from income and expenses", which is a different
  # answer from an explicit zero.
  validates :savings_rate, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 },
                           allow_nil: true
  validate :percent_inputs_are_numbers

  # The year-by-year planner. Mirrors the database checks.
  MODES = %w[traditional fire].freeze
  validates :end_age, numericality: { only_integer: true, greater_than_or_equal_to: 50, less_than_or_equal_to: 120 }
  validates :birth_year, numericality: { only_integer: true, greater_than_or_equal_to: 1900, less_than_or_equal_to: 2100 },
                         allow_nil: true
  validates :inflation_rate, presence: true, numericality: { greater_than: -1, less_than_or_equal_to: 1 }
  validates :mode, inclusion: { in: MODES }

  # Monte Carlo. Mirrors the database checks.
  validates :return_volatility, presence: true, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
  validates :success_target, presence: true, numericality: { greater_than: 0, less_than_or_equal_to: 1 }

  # The user's saved plan, or an unsaved one carrying the column defaults.
  # Never writes: opening a page must not create a row.
  def self.for(user)
    find_by(user: user) || new(user: user)
  end

  PERCENT_ATTRIBUTES = %i[safe_withdrawal_rate expected_annual_return savings_rate inflation_rate return_volatility success_target].freeze

  # The form speaks in percent; the columns hold fractions. Blank stays blank,
  # which for the savings rate means "derive it". Input that is not a number
  # is refused, not read as zero: "abc".to_d is 0, and an explicit 0% savings
  # rate switches off the derived one. The attribute keeps what it held, and
  # the error sits on the field the user typed into.
  PERCENT_ATTRIBUTES.each do |attribute|
    define_method(:"#{attribute}_percent") do
      value = public_send(attribute)
      value && (value * 100)
    end

    define_method(:"#{attribute}_percent=") do |percent|
      non_numeric_percents.delete(attribute)

      if percent.blank?
        public_send(:"#{attribute}=", nil)
      elsif (parsed = BigDecimal(percent.to_s.strip, exception: false))
        public_send(:"#{attribute}=", parsed / 100)
      else
        non_numeric_percents << attribute
      end
    end
  end

  # The account types whose balance is money the user could live off:
  # cash, and what is invested. A property or a vehicle is wealth, but not a
  # portfolio a withdrawal rate can be applied to.
  LIQUID_AND_INVESTMENT_TYPES = %w[Depository Investment Crypto].freeze

  # Money moved into an investment account is spending in IncomeStatement
  # while the family counts it so (investment_contributions_as_spending, on by
  # default), which can be right for a budget. For a FIRE plan it is always
  # saving: counted as spending, it would raise the FI number and lower the
  # derived savings rate at once. So the plan leaves it out whatever the
  # family's setting. Loan payments stay in the spending behind the savings
  # rate, because until a loan is paid off they are money the user has to
  # find every month.
  SAVING_KINDS = %w[investment_contribution].freeze

  # Living costs, which the FI number is built from, leave out loan payments
  # as well as contributions: a loan payment stops when the loan is paid off,
  # so it is not spending a retired portfolio has to fund every year. The
  # planner seeds its living-costs stream from the same figure, and each loan
  # gets its own stream, so counting its payment here too would count it twice.
  # The interest charged on a loan with repayment terms in a month it is paid
  # that way is left out too, unless the loan is still owed with no scheduled
  # payment left (see RetirementPlan::PaidLoanInterest).
  LIVING_COSTS_EXCLUDED_KINDS = %w[investment_contribution loan_payment].freeze

  # `as_of` dates the balances and the 12 whole months that living costs, and
  # the spending and income medians behind the savings rate, are read over.
  #
  # The assets come first: converting them can fetch and store a missing rate,
  # and the medians read stored rates only. Every account is converted, linked
  # or not, since the medians take in every account's spending.
  def projection(as_of:)
    assets_as_of(as_of)
    current_assets = funding_total(as_of)

    RetirementPlan::Projection.new(
      annual_living_costs: living_costs_line(as_of) || annual_living_costs(as_of),
      annual_expenses: annual_expenses(as_of),
      annual_income: annual_income(as_of),
      current_assets: current_assets,
      safe_withdrawal_rate: safe_withdrawal_rate,
      savings_rate: savings_rate
    )
  end

  # Only the savings side of #projection: tracked income, spending and the
  # saved rate, without the balances and living costs #projection converts
  # and queries. Its FI number and progress are left empty.
  def savings_projection(as_of:)
    RetirementPlan::Projection.new(annual_living_costs: 0, annual_expenses: annual_expenses(as_of), annual_income: annual_income(as_of),
                                   current_assets: 0, safe_withdrawal_rate: safe_withdrawal_rate, savings_rate: savings_rate)
  end

  def annual_income(as_of)
    income_statement.median_income(interval: "month", period: living_costs_period(as_of),
                                   excluding_entries: paid_loan_interest(as_of).covered_shares).to_d * 12
  end

  def annual_expenses(as_of)
    income_statement.median_expense(interval: "month", excluding_kinds: SAVING_KINDS, period: living_costs_period(as_of),
                                    excluding_entries: paid_loan_interest(as_of).covered_shares).to_d * 12
  end

  # --- The year-by-year planner ---------------------------------------------

  # The year-by-year projection for a traditional plan, retiring on the plan's
  # date (or on 1 January of #planned_retirement_year when that date is past,
  # or of `retirement_year`, when given). Nil until the plan has
  # a birth year and a retirement date: without them there is no end age and
  # no retirement to plan to. Nil too when retirement falls after the end age,
  # since there is then no retirement inside the plan to fund, and while the
  # plan has no spending from that year on (see #retirement_spending?). A FIRE
  # plan retires on 1 January of the year the solver answers, so its date's day
  # is never read.
  def simulation(as_of:, retirement_year: planned_retirement_year(as_of: as_of))
    return nil if retirement_year.nil? || !plannable?(as_of)
    return nil if retirement_year > birth_year + end_age
    return nil unless retirement_spending?(as_of: as_of, retirement_year: retirement_year)

    RetirementPlan::Simulation.new(**simulation_inputs(as_of:), retirement_year: retirement_year,
                                   retirement_on: retirement_day_in(retirement_year))
  end

  # The milestones on the path the planner draws: a quarter, a half, three
  # quarters and all of #projection's FI number, and Coast FI measured to the
  # plan's retirement date (in FIRE mode to 1 January of its year). The page
  # hands in the simulation it draws, so in FIRE mode they follow the path to
  # the solved retirement year.
  #
  # Coast FI needs the plan's saved retirement date. A FIRE plan that leaves
  # the date blank and relies on the solver gets the four FI milestones and
  # no Coast FI; the page should say why rather than show nothing.
  def milestones(as_of:, simulation: self.simulation(as_of: as_of))
    return [] if simulation.nil? || !plannable?(as_of)

    retirement_day = retirement_day_in(retirement_date&.year)
    RetirementPlan::Milestones.new(
      rows: simulation.rows, current_assets: simulation.current_assets,
      fi_number: projection(as_of: as_of).fi_number,
      expected_annual_return: expected_annual_return, inflation_rate: inflation_rate,
      retirement_year: retirement_date&.year, path_retirement_year: simulation.retirement_year,
      first_year: as_of.year, first_year_fraction: simulation.first_year_fraction, birth_year: birth_year,
      retirement_fraction: retirement_day ? BigDecimal(retirement_day.yday - 1) / retirement_day.end_of_year.yday : 0,
      value_at_retirement: simulation.value_at_retirement
    ).all
  end

  # FIRE mode: the earliest year the money lasts to the end age, among the
  # years that still have spending to fund. Nil while there are no years to
  # plan or no spending in any of them.
  def solve(as_of:)
    return nil unless plannable?(as_of)

    RetirementPlan::Solver.new(**simulation_inputs(as_of:)).call
  end

  # --- Monte Carlo -----------------------------------------------------------

  MONTE_CARLO_PATHS = 5_000

  # Fixed by the plan, so a plan always draws the same paths: the same inputs
  # give the same answer on every visit.
  def monte_carlo_seed
    Zlib.crc32(id.to_s)
  end

  # The run for this plan: retiring as #simulation does, or in
  # FIRE mode in the expected-returns year. Nil while the plan cannot be simulated, on the
  # same terms as #simulation: unsaved (the seed is the plan's id), no years
  # to plan, no retirement date, retirement after the end age, or no
  # spending from the retirement year on.
  def monte_carlo(as_of:)
    return nil if new_record? || !plannable?(as_of)

    year = monte_carlo_retirement_year(as_of)
    return nil if year.nil? || year > birth_year + end_age
    return nil unless retirement_spending?(as_of: as_of, retirement_year: year)

    projection = projection(as_of: as_of)
    RetirementPlan::MonteCarlo.new(
      simulation_inputs: simulation_inputs(as_of:), retirement_year: year,
      annual_income: projection.annual_income, savings_rate: projection.effective_savings_rate,
      volatility: return_volatility, seed: monte_carlo_seed, paths: MONTE_CARLO_PATHS,
      retirement_on: retirement_day_in(year)
    )
  end

  # The run's answers as plain values, so a caller can cache them. The
  # confident year is a full run for each candidate year and only FIRE mode
  # shows it, so it is searched for only there.
  def monte_carlo_result(as_of:)
    mc = monte_carlo(as_of: as_of)
    return nil if mc.nil?

    {
      as_of: as_of, retirement_year: mc.retirement_year, success_rate: mc.success_rate,
      stress_success_rate: mc.stress_success_rate,
      confident_year: (mc.confident_year(success_target) if mode == "fire"),
      percentiles: mc.percentiles, heatmap: mc.heatmap,
      expected_annual_return: mc.expected_annual_return, savings_rate: mc.savings_rate
    }
  end

  # Saves settings, the funding accounts and the first seeding of the streams
  # together, so a failure part-way leaves none of them behind. The assets are
  # converted first, so a provider call for a missing rate is not made under
  # the row lock. The lock reloads, so it is taken before the settings are
  # assigned: two saves of a saved plan at once queue on it, and the second
  # replaces the first's funding links rather than adding to them.
  #
  # `funding_account_ids` nil leaves the links alone; a list replaces them
  # with the accounts in it the plan can draw on, any other id dropped, and
  # an empty list returns the plan to the default set. False when a setting
  # is refused. A first save racing another on the one-plan-per-user index
  # raises ActiveRecord::RecordNotUnique; the caller saves onto the plan the
  # other created.
  def save_settings(attributes, funding_account_ids: nil, as_of: Date.current)
    convert_assets(as_of: as_of)

    saved = self.class.transaction do
      lock!
      update(attributes) || raise(ActiveRecord::Rollback)
      replace_funding_links(funding_account_ids) unless funding_account_ids.nil?
      seed_streams!(as_of: as_of)
      true
    end

    saved == true
  end

  # The accounts a user may fund the plan from: the ones the default funding
  # set draws on. Anything else, a property say, has no balance the funding
  # total counts, so linking it would leave the plan with nothing.
  def eligible_funding_accounts
    finance_accounts.where(accountable_type: LIQUID_AND_INVESTMENT_TYPES)
  end

  # Converts the asset balances into the family's currency, which can fetch
  # and store a missing exchange rate from the provider. A caller about to
  # lock the plan's row calls this first, so that call is not made under the
  # lock; #seed_streams! and #projection reuse the result.
  def convert_assets(as_of:)
    assets_as_of(as_of)
  end

  # Seeds the plan's streams from the user's spending and loans, once. Called
  # by the controller after a save, never on a page view, with the page's
  # reference date. The row lock reloads the plan, so two saves that race
  # here seed once between them. The plan is marked seeded every time, so a
  # seeded stream the user deletes does not come back.
  def seed_streams!(as_of:)
    # with_lock reloads the row; a new record has none, and would either fail
    # on streams.create! or be saved here as a side effect.
    raise ArgumentError, "seed_streams! needs a saved plan" if new_record?

    # As in #projection, converting the assets first can fetch and store a
    # missing rate the living-costs median then reads. Done before with_lock
    # rather than inside it, so the provider call does not run under that lock.
    # A caller that takes the lock earlier calls #convert_assets first.
    assets_as_of(as_of)

    with_lock do
      next if streams_seeded_on.present?

      seed_living_costs(as_of)
      seed_loans(as_of)
      update!(streams_seeded_on: as_of)
    end
  end

  # Accounts left out of the asset total for want of an exchange rate on the
  # reference date. The card says so rather than showing a quietly low figure.
  def unconverted_account_count(as_of:)
    funding_assets(as_of).unconverted_count
  end

  # Whether a retirement in `retirement_year` has spending to fund: an
  # expense the simulation counts, or a one-off it pays, in a year from then
  # to the end-age year.
  # Without one every withdrawal is zero, so the retirement would last on no
  # money at all, and the page should ask for spending instead.
  def retirement_spending?(as_of:, retirement_year: as_of.year)
    return false if birth_year.nil?

    last = RetirementPlan::Simulation.last_spending_year(streams_as_of(as_of).streams, birth_year + end_age, first_year: as_of.year)
    last.present? && last >= retirement_year
  end

  # The year a traditional plan retires in: the year of its retirement date,
  # or the reference year when that date is already past, since the plan
  # runs from the reference year. Nil without a retirement date.
  def planned_retirement_year(as_of:)
    [ retirement_date.year, as_of.year ].max if retirement_date
  end

  # The year the Living costs line has to be in force for the FI number to read
  # it: the first of retirement by the saved date, or with none the reference
  # year in FIRE mode, not the year the solver finds. Nil for a traditional plan
  # with no date.
  def living_costs_year(as_of:)
    planned_retirement_year(as_of: as_of) || (as_of.year if mode == "fire")
  end

  # The living costs line the plan added, while it is still an expense, under
  # whatever name it has now. A line the user adds is not one.
  def living_costs_stream
    streams.detect { |stream| stream.source == "seeded_living_costs" && stream.kind == "expense" }
  end

  # Whether the FI number would read the Living costs line but for a missing
  # exchange rate. Asks the conversion the FI number and the simulation share.
  def living_costs_without_rate?(as_of:)
    year = living_costs_year(as_of: as_of)
    line = living_costs_stream
    return false unless year && line&.amount_set_by_user && (line.start_year..line.end_year).cover?(year)

    converted_stream(line, as_of).nil?
  end

  # Whether the FI number reads the Living costs line the user set, rather
  # than the last 12 months' spending.
  def living_costs_from_line?(as_of:)
    living_costs_line(as_of).present?
  end

  # Whether the plan has years to plan: its owner born by the reference year
  # and the end age not yet past.
  def years_to_plan?(as_of:)
    birth_year.present? && birth_year <= as_of.year && birth_year + end_age >= as_of.year
  end

  # Streams left out of the simulation for want of an exchange rate into the
  # family's currency. An expense left out makes the plan look better than it
  # is, so the page should warn when this is above zero.
  def unconverted_stream_count(as_of:)
    streams_as_of(as_of).left_out.size
  end

  # Whether spending left out for want of a rate would count from
  # `retirement_year` on, once its rate arrives: what the plan waits on
  # rather than has none of.
  def unconverted_retirement_spending?(as_of:, retirement_year:)
    return false if birth_year.nil?

    last = RetirementPlan::Simulation.last_spending_year(streams_as_of(as_of).left_out, birth_year + end_age, first_year: as_of.year)
    last.present? && last >= retirement_year
  end

  # The streams the simulation reads: each converted into the family's
  # currency at `as_of`'s rate, those with no rate left out.
  def converted_streams(as_of:)
    streams_as_of(as_of).streams
  end

  private
    def non_numeric_percents
      @non_numeric_percents ||= Set.new
    end

    def percent_inputs_are_numbers
      non_numeric_percents.each { |attribute| errors.add(:"#{attribute}_percent", :not_a_number) }
    end

    AssetTotal = Data.define(:total, :unconverted_count)
    # `left_out`: the streams with no rate, by kind and years only.
    SimulationStreams = Data.define(:streams, :left_out)

    # A plan runs from the reference year to the end-age year. With no years
    # to plan an empty table would read as a plan that lasts, and so would a
    # plan with no spending in any of them, which withdraws nothing.
    def plannable?(as_of)
      years_to_plan?(as_of: as_of) && retirement_spending?(as_of: as_of)
    end

    # The day a traditional plan retires on, when it falls in `year`. Nil for a
    # FIRE plan, which retires on 1 January of the year the solver answers, and
    # when the plan retires in another year than its date's.
    def retirement_day_in(year)
      retirement_date if mode != "fire" && retirement_date&.year == year
    end

    # Called only for a plannable plan, so `solve` always answers. A FIRE
    # plan that never lasts is run retiring in the last year the solver
    # tried, the last with spending to fund.
    def monte_carlo_retirement_year(as_of)
      return planned_retirement_year(as_of: as_of) unless mode == "fire"

      solve(as_of: as_of).retirement_year ||
        RetirementPlan::Simulation.last_spending_year(streams_as_of(as_of).streams, birth_year + end_age, first_year: as_of.year)
    end

    # Two spending figures, on purpose. The contribution before retirement is
    # #projection's: income less the median month over the last 12 whole
    # months, without contributions, loan payments in. Spending after it is
    # the streams. The living-costs stream is seeded once from
    # #annual_living_costs, the figure the FI number is built from. Once the
    # user sets its amount the FI number reads the line instead
    # (#living_costs_line); unset or deleted, it follows the last 12 months'
    # spending. The planner says so beside the streams.
    def simulation_inputs(as_of:)
      {
        as_of: as_of,
        current_assets: funding_total(as_of),
        annual_contribution: projection(as_of: as_of).annual_contribution,
        expected_annual_return: expected_annual_return,
        inflation_rate: inflation_rate,
        streams: RetirementPlan::Simulation.value_streams_on(streams_as_of(as_of).streams, as_of: as_of, inflation_rate: inflation_rate),
        birth_year: birth_year,
        end_age: end_age
      }
    end

    # Each stream in the family's currency. A stream with no rate into it is
    # left out and counted (see #unconverted_stream_count), as an account with
    # none is left out of the asset total.
    def streams_as_of(as_of)
      @streams_as_of ||= {}
      @streams_as_of[as_of] ||= begin
        left_out = streams.reject { |stream| converted_stream(stream, as_of) }.map do |stream|
          RetirementPlan::Simulation::Stream.new(kind: stream.kind, annual_amount: stream.annual_amount,
                                                 start_year: stream.start_year, end_year: stream.end_year)
        end
        converted = streams.filter_map { |stream| converted_stream(stream, as_of) }
        SimulationStreams.new(streams: converted, left_out: left_out)
      end
    end

    # Nil with no rate. Kept either way: a lookup that failed can succeed a
    # moment later, and the FI number and the simulation have to agree on
    # whether a line counts.
    def converted_stream(stream, as_of)
      @converted_streams ||= {}
      @converted_streams.fetch([ stream, as_of ]) do |key|
        @converted_streams[key] = begin
          stream.to_simulation_stream(currency: user.family.currency, date: as_of)
        rescue Money::ConversionError
          nil
        end
      end
    end

    # Linked accounts when any the user picked can still fund the plan,
    # otherwise the default set. A deleted account takes its link with it; one
    # hidden, excluded from reports or no longer shared keeps its link but
    # leaves the eligible set, and falls back the same way rather than
    # funding the plan with nothing.
    #
    # Progress, the simulation and the milestones all measure this one total.
    def funding_total(as_of)
      funding_assets(as_of).total
    end

    def funding_assets(as_of)
      @funding_assets ||= {}
      @funding_assets[as_of] ||= begin
        linked = eligible_funding_accounts.where(id: funding_links.select(:account_id))
        linked.exists? ? asset_total(as_of, linked) : assets_as_of(as_of)
      end
    end

    def replace_funding_links(account_ids)
      funding_links.destroy_all
      eligible_funding_accounts.where(id: Array(account_ids).compact_blank).find_each do |account|
        funding_links.create!(account: account)
      end
    end

    def seed_living_costs(as_of)
      annual = annual_living_costs(as_of)
      return unless annual.positive?

      streams.create!(kind: "expense", source: "seeded_living_costs", indexed: true, valued_on: as_of,
                      name: I18n.t("retirement_plans.streams.seeded.living_costs"), annual_amount: annual)
    end

    # Each loan's repayment, at the payment in force on the reference date,
    # until the year its projection pays it off. A loan its repayment no
    # longer clears has no payoff date, but the contract still asks for that
    # repayment until maturity, so its stream ends there. A loan whose
    # projection does not apply (nothing left to pay, or no payments left)
    # seeds nothing rather than an invented figure. The repayment is kept in
    # the loan's own currency and converted when the plan is simulated, as
    # any stream is, so a loan with no rate yet is seeded all the same and
    # counted by #unconverted_stream_count until the rate arrives.
    def seed_loans(as_of)
      finance_accounts.where(accountable_type: "Loan").includes(:accountable).find_each do |account|
        projection = Loan::PayoffProjection.new(account.accountable, as_of: as_of)
        next unless projection.applicable?

        schedule = account.accountable.amortization_schedule
        payment = schedule&.payment_in_force(as_of)
        next if payment.nil?

        end_date = projection.payoff_date || schedule.payoff_date
        # Twelve: AmortizationSchedule#payment_schedule is monthly.
        streams.create!(kind: "expense", source: "seeded_loan", indexed: false, valued_on: as_of, account: account, name: account.name,
                        annual_amount: payment.amount * 12, currency: payment.currency.iso_code, end_year: end_date.year)
      end
    end

    # The 12 whole months before the reference date's month, for living costs
    # and the savings rate alike. The median is taken over the months in it
    # with spending (or income): a month with none is left out, not counted
    # as zero.
    def living_costs_period(as_of)
      month_start = as_of.beginning_of_month
      Period.custom(start_date: month_start - 12.months, end_date: month_start - 1.day)
    end

    # The Living costs line's amount once the user has set it, valued as the
    # simulation values it: in the family's currency and, when indexed,
    # carried by the plan's inflation to the reference date. It counts only
    # while in force in #living_costs_year. Nil otherwise, or with no rate to
    # convert it, so the FI number reads the last 12 months' spending instead.
    def living_costs_line(as_of)
      first_year = living_costs_year(as_of: as_of)
      line = living_costs_stream
      return nil unless first_year && line&.amount_set_by_user

      valued = converted_stream(line, as_of)
      return nil unless valued&.active_in?(first_year, first_year)

      RetirementPlan::Simulation.value_streams_on([ valued ], as_of: as_of, inflation_rate: inflation_rate).first.annual_amount
    end

    def annual_living_costs(as_of)
      income_statement.median_expense(
        interval: "month", excluding_kinds: LIVING_COSTS_EXCLUDED_KINDS, period: living_costs_period(as_of),
        excluding_entries: paid_loan_interest(as_of).repaid_entry_ids.index_with(1)
      ).to_d * 12
    end

    # The same scope InvestmentStatement#investment_accounts uses:
    # what this user counts in their own finances. Family-wide would show a
    # member the combined balance of accounts never shared with them.
    def finance_accounts
      user.family.accounts.visible.included_in_reports.included_in_finances_for(user)
    end

    # Account scope passed explicitly, as Goal#median_monthly_expense does, so
    # the figures are this plan's user's whoever happens to be Current.
    def income_statement
      @income_statement ||= IncomeStatement.new(user.family, user: user, accounts: finance_accounts)
    end

    def paid_loan_interest(as_of)
      @paid_loan_interest ||= {}
      @paid_loan_interest[as_of] ||= RetirementPlan::PaidLoanInterest.new(
        user.family, account_ids: income_statement.included_account_ids, date_range: living_costs_period(as_of).date_range, as_of: as_of
      )
    end

    def assets_as_of(as_of)
      @assets_as_of ||= {}
      @assets_as_of[as_of] ||= asset_total(as_of, finance_accounts)
    end

    # `exchange_to` goes through ExchangeRate.find_or_fetch_rate, the repo-wide
    # path: with no rate stored within five days of the date it asks the
    # provider and stores the answer, so a page view can make one call and one
    # write per foreign-currency account. ConversionError is rescued only after
    # that.
    def asset_total(as_of, accounts)
      currency = user.family.currency
      total = BigDecimal("0")
      unconverted = 0

      latest_balances(as_of, accounts).each do |row|
        total += Money.new(row.balance, row.currency).exchange_to(currency, date: as_of).amount
      rescue Money::ConversionError
        unconverted += 1
      end

      AssetTotal.new(total: total, unconverted_count: unconverted)
    end

    # Each account's latest balance on or before the reference date, in the
    # account's own currency.
    def latest_balances(as_of, accounts)
      # By id rather than `merge`: the finance scope is DISTINCT, which cannot
      # sit in front of DISTINCT ON.
      Balance
        .joins(:account)
        .where(account_id: accounts.where(accountable_type: LIQUID_AND_INVESTMENT_TYPES).select(:id))
        .where("balances.date <= ?", as_of)
        .where("balances.currency = accounts.currency")
        .select("DISTINCT ON (balances.account_id) balances.account_id, balances.balance, balances.currency")
        .order("balances.account_id, balances.date DESC")
    end
end
