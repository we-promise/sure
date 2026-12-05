# Everything a zakat calculation reads from the database, loaded once:
# the accounts that count in the user's finances, their zakat settings, daily
# balances over the look-back window and payments already made. Several
# calculations (the madhab lens, what-if simulations) share one dataset, so
# comparing five schools costs one set of queries, not five.
class Zakat::Dataset
  # Long enough to find a hawl that began up to three lunar years ago and to
  # assess missed years; older history is not loaded.
  LOOKBACK_DAYS = 3 * 365 + 30

  attr_reader :user, :family, :as_of, :currency

  def initialize(user:, as_of: Date.current, currency: nil)
    @user = user
    @family = user.family
    @as_of = as_of
    @currency = currency || family.primary_currency_code
  end

  def profile_record
    return @profile_record if defined?(@profile_record)

    @profile_record = ZakatProfile.find_by(user: user)
  end

  def accounts
    @accounts ||= BalanceSheet::HistoricalAccountScope.new(family, user: user)
      .relation
      .includes(:accountable)
      .order(:name)
      .to_a
  end

  def account_ids
    accounts.map(&:id)
  end

  def settings
    @settings ||= ZakatAccountSetting.where(user: user).where(account_id: account_ids).index_by(&:account_id)
  end

  def treatment_for(account)
    @treatments ||= {}
    @treatments[account.id] ||= Zakat::AccountTreatment.new(account, setting: settings[account.id])
  end

  def earliest_balance_date
    return @earliest_balance_date if defined?(@earliest_balance_date)

    @earliest_balance_date = account_ids.any? ? Balance.where(account_id: account_ids).minimum(:date) : nil
  end

  def start_date
    @start_date ||= begin
      floor = as_of - LOOKBACK_DAYS
      earliest = earliest_balance_date || as_of
      override = profile_record&.hawl_start_override
      # Gold or silver with no acquired date has been owned all along.
      held_since = metal_holdings.map { |holding| holding.acquired_on || floor }.min
      candidates = [ earliest, override, held_since ].compact
      [ candidates.min, floor ].max.then { |d| [ d, as_of ].min }
    end
  end

  def balances
    @balances ||= Zakat::DailyBalances.new(
      account_ids: account_ids, currency: currency, start_date: start_date, end_date: as_of
    )
  end

  # Disabled accounts count until the day before they were disabled, as in
  # the net worth series.
  def active_until(account)
    return nil unless account.disabled?

    (account.disabled_at || account.updated_at).to_date - 1
  end

  # Gold and silver the user entered by weight (ZakatMetalHolding).
  def metal_holdings
    @metal_holdings ||= ZakatMetalHolding.where(user: user).ordered.to_a
  end

  def payment_ledger
    @payment_ledger ||= Zakat::PaymentLedger.new(
      user: user, profile_record: profile_record, currency: currency, account_ids: account_ids
    )
  end

  def nisab_for(profile)
    @nisab ||= {}
    @nisab[[ profile.nisab_metals, profile.nisab_grams("gold"), profile.nisab_grams("silver") ]] ||=
      Zakat::NisabSeries.new(family: family, profile: profile, start_date: start_date, end_date: as_of, currency: currency)
  end

  def syncing?
    BalanceSheet.new(family, user: user).syncing?
  rescue StandardError
    false
  end

  # Invalidated by any completed sync, account change or exchange-rate update,
  # plus the user's zakat settings and the latest metal price.
  def cache_key(profile)
    [
      family.build_cache_key("zakat_v1_#{user.id}", invalidate_on_data_updates: true),
      profile.cache_key,
      as_of.iso8601,
      currency,
      profile_record&.updated_at&.to_i,
      ZakatAccountSetting.where(user: user).maximum(:updated_at)&.to_i,
      ZakatPayment.where(user: user).maximum(:updated_at)&.to_i,
      ZakatMetalHolding.where(user: user).maximum(:updated_at)&.to_i,
      ZakatMetalHolding.where(user: user).count,
      ZakatMetalPrice.visible_to(family).maximum(:updated_at)&.to_i,
      ExchangeRate.updated_at_version
    ].join(":")
  end
end
