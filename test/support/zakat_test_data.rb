module ZakatTestData
  def enable_zakat_preview(user)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    user.family.update!(auto_sync_on_login: false)
  end

  def create_zakat_cash(user, closing_on: Date.current - 2, currency: "USD", opening: 10_000, inflow: 2_000)
    account = Account.create_and_sync({ family: user.family, owner: user, name: "Zakat test cash", currency:,
      balance: opening, accountable: Depository.new }, skip_initial_sync: true, opening_balance_date: closing_on - 355)
    account.entries.create!(name: "Retained income", date: closing_on, currency:, amount: -inflow, entryable: Transaction.new)
    account
  end

  def sync_zakat_account(account)
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    account.sync_later.perform
    assert_predicate account.latest_sync_record, :completed?
  end

  def synthetic_zakat_policy(debt_treatment: :no_debts)
    Zakat::Policy::Pack.new(id: "synthetic-cash-v1", version: "1", approval_reference: "test fixture only", madhhab: :hanafi,
      monetary_group: :owned_cash, debt_treatment:, essential_needs: :no_additional_deduction, nisab_basis: :silver,
      weights: { silver: BigDecimal("595") }.freeze, calendar: :confirmed_lunar_dates, rate: BigDecimal("0.025"),
      rounding: :half_up, freshness_days: 0)
  end

  def save_zakat_period(user, account, closing_on, policy: nil, quote: "10")
    if policy
      Zakat::Policy.stubs(:current).returns(policy)
      Zakat::Policy.stubs(:resolve).with(policy.id, policy.version).returns(policy)
    end
    start = closing_on - 354
    [ start, closing_on ].each do |date|
      settings = { currency: "USD", capacity_status: "confirmed_eligible", hawl_start_on: start,
        lunar_anniversary_on: closing_on, continuity_status: "confirmed_no_depletion", inventory_complete: true,
        no_other_qualifying_debts: true, silver_price_per_gram: quote, silver_quote_on: date,
        silver_quote_currency: "USD", silver_quote_source: "Synthetic quote for tests" }
      zakat_writer(user, date).save_date(settings)
      zakat_writer(user, date).save_asset(account.id, confirmed_zakat_cash)
    end
  end

  def confirmed_zakat_cash
    { purpose: "owned_savings", ownership_status: "confirmed", entrusted_amount: "0",
      prohibited_remaining_amount: "0", other_approved_exclusion_amount: "0" }
  end

  def zakat_writer(user, date, revision: Zakat::Profile.find_by(user: user)&.input_revision || 0)
    Zakat::InputWriter.new(user: user, as_of: date, revision: revision)
  end

  def read_zakat(user, date)
    Zakat::AssessmentReader.new(user: user, requested_date: date).call
  end

  def calculate_zakat(user, date)
    Zakat::Engine.new.call(read_zakat(user, date))
  end
end
