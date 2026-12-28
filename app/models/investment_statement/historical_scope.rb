# The account scope behind InvestmentStatement's chart series.
#
# Unlike InvestmentStatement#investment_accounts (visible accounts only), this
# scope is *historical*: it also includes disabled accounts, exactly the way
# net worth is charted (see BalanceSheet::HistoricalAccountScope). Closing a
# broker must not retroactively erase its history from the portfolio chart --
# the value the user held last March is still the value they held last March.
#
# The trade-off is a documented divergence: the last point of a series is the
# *historical* portfolio value, while InvestmentStatement#portfolio_value is
# the *live* one. They coincide unless a disabled account's last balance is
# non-zero, in which case the series' final point includes that residual
# balance (up to the account's cut-off date) and portfolio_value does not.
class InvestmentStatement::HistoricalScope
  INVESTMENT_ACCOUNTABLE_TYPES = %w[Investment Crypto].freeze

  # `account_ids` narrows the scope to those accounts; nil keeps every one.
  def initialize(family, user: nil, account_ids: nil)
    @family = family
    @user = user
    @account_scope = account_ids
  end

  def accounts
    @accounts ||= begin
      relation = BalanceSheet::HistoricalAccountScope
        .new(family, user: user)
        .relation
        .where(accountable_type: INVESTMENT_ACCOUNTABLE_TYPES)
      relation = relation.where(id: account_scope) if account_scope
      relation.to_a
    end
  end

  def account_ids
    @account_ids ||= accounts.map(&:id)
  end

  # The last date each disabled account still contributes to a series: the
  # cut-off net worth uses, from the one place it is defined, so a closed
  # broker drops out of the chart on the day it was disabled rather than
  # carrying its final balance forward forever.
  def active_until_dates
    @active_until_dates ||= BalanceSheet::HistoricalAccountScope.active_until_dates(accounts)
  end

  private
    attr_reader :family, :user, :account_scope
end
