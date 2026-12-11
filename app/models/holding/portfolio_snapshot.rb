# Captures the most recent holding quantities for each security in an account's portfolio.
# Returns a portfolio hash compatible with the reverse calculator's format.
class Holding::PortfolioSnapshot
  attr_reader :account

  def initialize(account)
    @account = account
  end

  # Returns a hash of {security_id => qty} representing today's starting portfolio.
  # Includes all securities from trades (with 0 qty if no holdings exist).
  def to_h
    build
    @portfolio
  end

  # The date each quantity in #to_h was actually observed on, by security id.
  #
  # A provider snapshot can be days old -- a sync that failed, retried late, or
  # ran against a provider that had not refreshed -- and the reverse calculator
  # starts these quantities at today. Without knowing when each was true it
  # cannot tell a quantity that is current from one that predates a corporate
  # action. Securities present only through trades have no observed quantity
  # and no date.
  def effective_dates
    build
    @effective_dates
  end

  private
    def build
      return if defined?(@portfolio) && @portfolio

      # Start with all securities from trades initialized to 0
      @portfolio = account.trades
        .pluck(:security_id)
        .uniq
        .each_with_object({}) { |security_id, hash| hash[security_id] = 0 }
      @effective_dates = {}

      closed_provider_security_ids.each { |security_id| @portfolio[security_id] = 0 }

      latest_holdings_scope.each do |holding|
        @portfolio[holding.security_id] = holding.qty
        @effective_dates[holding.security_id] = holding.date
      end
    end

    # What a closed provider reported, it no longer holds. A calculated row
    # can take the slot of the zero row that closed the position, so the
    # securities start at zero and the walk overwrites those rows.
    def closed_provider_security_ids
      provider_rows = account.holdings.where.not(account_provider_id: nil)
      provider_rows.where.not(id: provider_rows.from_open_providers([ account.id ])).distinct.pluck(:security_id)
    end

    def latest_holdings_scope
      if account.holdings.where.not(account_provider_id: nil).exists?
        account.current_provider_holdings
      else
        account.holdings
          .select("DISTINCT ON (security_id) holdings.*")
          .order(:security_id, date: :desc)
      end
    end
end
