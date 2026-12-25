class BalanceSheet
  include Monetizable

  monetize :net_worth

  attr_reader :family, :user

  def initialize(family, user: nil)
    @family = family
    @user = user || Current.user
  end

  def assets
    @assets ||= ClassificationGroup.new(
      classification: "asset",
      currency: family.currency,
      accounts: sorted(account_totals.asset_accounts)
    )
  end

  def liabilities
    @liabilities ||= ClassificationGroup.new(
      classification: "liability",
      currency: family.currency,
      accounts: sorted(account_totals.liability_accounts)
    )
  end

  def classification_groups
    [ assets, liabilities ]
  end

  def account_groups
    [ assets.account_groups, liabilities.account_groups ].flatten
  end

  # The institution bundles among the user's accounts, in every group.
  def institution_bundles
    account_groups.flat_map { |group| group.institution_bundles(institution_groups: family.institution_group_settings) }
  end

  # The institution bundle with that slug among the user's accounts, or nil.
  # Only that bundle is built (a sidebar loads one sparkline per bundle).
  def institution_bundle(slug)
    group_key, _, digest = slug.to_s.rpartition("-")
    account_groups.find { |group| group.key == group_key }
      &.institution_bundle_by_digest(digest, institution_groups: family.institution_group_settings)
  end

  def net_worth
    assets.total - liabilities.total
  end

  # If the user hasn't selected anything, we just default to checking accounts and cash
  NET_CASH_DEFAULT_DEPOSITORY_SUBTYPES = %w[checking cash].freeze

  NET_CASH_ACCOUNTABLE_TYPES = %w[Depository CreditCard].freeze

  def net_cash_account_choices
    accounts = ClassificationGroup.counted_accounts(sorted(account_totals.asset_accounts) + sorted(account_totals.liability_accounts))
    accounts.select { |row| NET_CASH_ACCOUNTABLE_TYPES.include?(row.accountable_type) }
  end

  def net_cash_accounts(account_ids: nil)
    return net_cash_account_choices.select { |row| account_ids.include?(row.id) } if account_ids

    net_cash_account_choices.select do |row|
      row.accountable_type == "CreditCard" ||
        NET_CASH_DEFAULT_DEPOSITORY_SUBTYPES.include?(row.subtype.presence || Depository::DEFAULT_SUBTYPE)
    end
  end

  def net_cash(accounts)
    total = accounts.sum do |row|
      row.classification == "asset" ? row.converted_balance : -row.converted_balance
    end
    Money.new(total, currency)
  end

  def net_worth_series(period: Period.last_30_days)
    net_worth_series_builder.net_worth_series(period: period)
  end

  def currency
    family.currency
  end

  def syncing?
    sync_status_monitor.syncing?
  end

  private
    def sync_status_monitor
      @sync_status_monitor ||= SyncStatusMonitor.new(family)
    end

    def account_totals
      @account_totals ||= AccountTotals.new(family, user: user, sync_status_monitor: sync_status_monitor)
    end

    def net_worth_series_builder
      @net_worth_series_builder ||= NetWorthSeriesBuilder.new(family, user: user)
    end

    def sorted(accounts)
      order = user&.account_order || AccountOrder.default
      order.sort(accounts, manual_order: user&.manual_account_order || {})
    end
end
