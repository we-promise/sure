# frozen_string_literal: true

class Assistant::Function::GetPortfolioPerformance < Assistant::Function
  include Assistant::Function::PortfolioSupport

  MARKET_NOTE = "unvalued_journal_days is above 0: this includes the value of securities moved in or out " \
    "that could not be priced, which is not a gain or a loss. Say so if you quote it."
  REVALUATIONS_NOTE = "flows_known is false: this includes money paid into or taken out of accounts that keep " \
    "no record of it, which is not a gain or a loss. Say so if you quote it."

  class << self
    def name
      "get_portfolio_performance"
    end

    def description
      <<~INSTRUCTIONS
        Returns how the user's investment and crypto accounts performed over a period,
        as the portfolio page shows it: time-weighted return (the investments' own
        performance, with deposits and withdrawals removed), money-weighted return,
        volatility, maximum drawdown, and what drove the change in value (drivers).

        period is the range measured, which can be shorter than the one asked for:
        it starts where the accounts' recorded history does and ends no later than
        today, or the last day before all of them were closed. Name these dates with
        the figures. drivers.value_close is the value at that end, not what is held
        now. The page counts the empty days before that start and after that closing,
        so its volatility, money-weighted and annualised returns can differ when
        history begins or ends inside the period.
        Use period "all_time" for everything since the beginning.

        drivers.external_net is the money and securities that crossed the boundary
        of the investment and crypto accounts. For a broker that keeps its cash in
        a separate account, that includes purchases and sales settled from it. Do
        not answer "how much did I put in?" from it. Income paid into such a cash
        account is not in drivers.income.

        The money-weighted return, in the portfolio page's words: #{I18n.t("portfolios.performance.mwr_hint", locale: :en)}

        flows_known is false when some account has no record of the money paid into
        or taken out of it. That money then counts as return, so call the
        time-weighted figure a change in value, not a return.

        money_weighted_ambiguous is true when the deposits and withdrawals may fit
        more than one rate, so the money-weighted figures may be one of several
        that solve the same flows. Report the figure, and say it may not be the
        only one. It is false whenever the money-weighted return is null.

        A figure is null when it is withheld, never when it is zero:
        - annualised returns need at least a year of history, and a loss of more
          than everything has no yearly rate;
        - rate_missing means a currency had no exchange rate in the period, so no
          return or driver is reported rather than one converted at a guessed rate;
        - suppressed_days counts the days that could not be measured. Each counts
          as a zero return, and a security moved in or out without a value on such
          a day also withholds the money-weighted return. unvalued_journal_days
          counts those days: the securities' value is then in drivers.market;
        - money_weighted_withheld_because is set when neither rate_missing nor
          return_scopes explains a null money-weighted return;
        - return_scopes lists each account with history in the period, the return
          methods its records support, and withheld_because when one is not. One
          account that cannot support the money-weighted method withholds that
          figure for the whole portfolio; the time-weighted figures are withheld
          only when no account holds a balance on two days of the period.
        Say why a figure is missing instead of treating it as 0.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(required: [], properties: period_properties)
  end

  # "Today" is the family's: a chat is answered in a job, which runs in the
  # app's time zone.
  def call(params = {})
    Time.use_zone(family.resolved_time_zone) { measure(params) }
  end

  private
    def measure(params)
      forget_previous_call

      requested = resolve_period(params)
      return requested if requested.is_a?(Hash)

      period = measured_period(requested)
      return unavailable(requested) if period.nil?

      performance = investment_statement.performance(period: period)

      {
        period: period_summary(period),
        currency: family.currency,
        available: true,
        rate_missing: performance.rate_missing?,
        flows_known: performance.flows_known?,
        time_weighted_return: percent(performance.time_weighted_return),
        annualized_time_weighted_return: percent(performance.annualized_time_weighted_return),
        money_weighted_return: percent(performance.money_weighted_return),
        annualized_money_weighted_return: percent(performance.annualized_money_weighted_return),
        money_weighted_withheld_because: money_weighted_withheld_because(performance),
        money_weighted_ambiguous: performance.money_weighted_return_ambiguous?,
        volatility: percent(performance.volatility),
        max_drawdown: percent(performance.max_drawdown),
        suppressed_days: performance.suppressed_dates.size,
        unvalued_journal_days: performance.drivers[:unvalued_journal_days],
        return_scopes: return_scope_rows(period),
        drivers: drivers(performance)
      }
    end

    # What each account's records support, so a withheld return comes with its
    # reason. Only accounts with balance rows in the period: one with none
    # neither contributes nor withholds, which is how Portfolio::Performance
    # treats it.
    def return_scope_rows(period)
      return_scopes(period).values
        .select { |scope| scope.balance_days.positive? }
        .sort_by { |scope| scope.account.name.to_s }
        .map do |scope|
          {
            account_id: scope.account.id,
            account: scope.account.name,
            tracking: scope.kind.to_s,
            time_weighted_return: scope.supports_time_weighted_return?,
            money_weighted_return: scope.supports_money_weighted_return?,
            withheld_because: withheld_because(scope)
          }
        end
    end

    def withheld_because(scope)
      if scope.insufficient?
        "Fewer than two days of balance history in the period, so the account has no return of its own; " \
          "it withholds the portfolio's money-weighted figure. The portfolio's time-weighted figure still counts it from the day it appears."
      elsif scope.valuation_tracked?
        "Valued by valuations, with no record of money paid in or out, so its time-weighted figure " \
          "is a value return and it has no money-weighted return; it withholds the portfolio's money-weighted figure."
      end
    end

    # The reason rate_missing and return_scopes do not already give.
    def money_weighted_withheld_because(performance)
      return if performance.money_weighted_return || performance.rate_missing? || !performance.flows_known?

      if performance.drivers[:unvalued_journal_days].positive?
        "A security was moved in or out on a day its holdings could not be fully valued."
      else
        "The money-weighted return could not be calculated from this period's values and the money paid in and taken out."
      end
    end

    # When a rate is missing the sums leave out the amounts they could not
    # convert, so they are withheld with the returns. The two counts of days are
    # not amounts, and are reported on their own. The notes are the ones the
    # portfolio page shows under the same conditions.
    def drivers(performance)
      return nil if performance.rate_missing?

      amounts = performance.drivers.except(:suppressed_days, :unvalued_journal_days).transform_values { |amount| money(amount) }
      amounts[:market][:note] = MARKET_NOTE if performance.drivers[:unvalued_journal_days].positive?
      amounts[:revaluations][:note] = REVALUATIONS_NOTE unless performance.flows_known? || performance.drivers[:revaluations].zero?
      amounts
    end
end
