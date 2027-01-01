# frozen_string_literal: true

# Rules for manual price entry, shared by the holdings UI and the API so the
# two surfaces cannot drift. Prices are shared across families and only a
# position that survives the queued sync may be priced: one backed by a trade,
# or held in a linked account whose provider owns its holdings.
class Security::ManualPriceEligibility
  def initialize(security:, accounts:)
    @security = security
    @accounts = accounts
  end

  def eligible_security?
    !security.cash? && security.offline? && security.offline_reason.blank? && security.price_provider.blank?
  end

  # Accounts whose holdings survive the sync a write queues. An unlinked
  # account's forward sync rebuilds holdings from trades and purges every
  # other non-provider row, so a position no trade backs would be removed
  # rather than revalued.
  def referencing_accounts
    traded = Account.where(id: Trade.joins(:entry).where(security: security).select("entries.account_id"))
    provider_held = Account.where(id: Holding.where(security: security).select(:account_id))
      .where(id: Account.linked.select(:id))

    Account.where(id: accounts.select(:id)).and(traded.or(provider_held))
  end

  def eligible?
    eligible_security? && referencing_accounts.exists? && allowed_currencies.any?
  end

  # The importer's own currency preference: existing prices, then the
  # caller's trades, then their holdings. One value can be filled in for the
  # user; several require an explicit choice.
  def allowed_currencies
    existing = security.prices.distinct.order(:currency).pluck(:currency)
    return existing if existing.any?

    # The importer validates against these same accounts, so offer only the
    # currencies it can actually accept rather than any writable account's.
    # With no stored prices it fixes one currency from the caller's trades (or
    # holdings) and rejects a mixed-currency account set, so an ambiguous
    # position must not show a selector whose options all fail to save.
    scope = referencing_accounts.select(:id)
    from_trades = Trade.joins(:entry)
      .where(security: security, entries: { account_id: scope })
      .where.not(currency: nil).distinct.order(:currency).pluck(:currency)
    currencies = from_trades.any? ? from_trades : Holding.where(security: security, account_id: scope)
      .where.not(currency: nil).distinct.order(:currency).pluck(:currency)

    currencies.one? ? currencies : []
  end

  private
    attr_reader :security, :accounts
end
