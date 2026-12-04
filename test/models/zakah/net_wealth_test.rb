require "test_helper"
require "ostruct"

class Zakah::NetWealthTest < ActiveSupport::TestCase
  include BalanceTestHelper
  include EntriesTestHelper

  setup do
    # Fixture balance rows set only `balance`; their end_balance reads 0.
    Balance.delete_all
    @user = users(:family_admin)
    @depository = accounts(:depository)
    @day = Date.new(2026, 6, 1)
    @subject = Zakah::NetWealth.new(@user)
  end

  test "with no answers saved the total is unknown" do
    result = @subject.on(@day)

    assert_nil result.zakatable_total
    assert_equal [ Zakah::NetWealth::NO_ACCOUNTS_CHOSEN ], result.total_gaps
    assert_empty result.lines
  end

  test "answers saved with nothing ticked total zero" do
    ZakahAccountSetting.create!(user: @user, account: @depository, included: false)

    result = @subject.on(@day)

    assert_equal usd(0), result.zakatable_total
    assert_empty result.total_gaps
  end

  test "a ticked depository counts its whole balance" do
    tick(@depository)
    create_balance(account: @depository, date: @day - 3, balance: 5000)

    result = @subject.on(@day)
    line = result.lines.sole

    assert_equal usd(5000), line.value
    assert_equal :depository, line.ruling_key
    assert_equal :full_balance, line.treatment
    assert_equal @day - 3, line.history_starts_on
    assert_empty line.gaps
    assert_equal usd(5000), result.zakatable_total
    assert_empty result.total_gaps
    assert_equal({ zakatable_total: [] }, result.amount_gaps)
    assert_equal [ Zakah::Gap::NOT_BUILT ], result.gaps
  end

  test "a past date reads the latest row on or before it" do
    tick(@depository)
    create_balance(account: @depository, date: @day - 10, balance: 1000)
    create_balance(account: @depository, date: @day - 2, balance: 3000)

    assert_equal usd(1000), @subject.on(@day - 5).zakatable_total
    assert_equal usd(3000), @subject.on(@day - 2).zakatable_total
    assert_equal usd(3000), @subject.on(@day).zakatable_total
  end

  test "before history that starts from a recorded zero, the account is zero" do
    tick(@depository)
    create_valuation(account: @depository, date: @day, amount: 0, kind: "opening_anchor")
    create_balance_with_flows(account: @depository, date: @day, start_balance: 0, end_balance: 300, cash_flow: 300)

    line = @subject.on(@day - 1).lines.sole

    assert_equal usd(0), line.value
    assert_empty line.gaps
  end

  test "a backfilled reconciliation before the opening anchor leaves earlier days unknown" do
    tick(@depository)
    create_valuation(account: @depository, date: @day, amount: 5000, kind: "opening_anchor")
    create_valuation(account: @depository, date: @day - 10, amount: 5000)
    create_balance_with_flows(account: @depository, date: @day - 10, start_balance: 0, end_balance: 5000)
    create_balance(account: @depository, date: @day, balance: 5000)

    before = @subject.on(@day - 11)

    assert_nil before.lines.sole.value
    assert_equal [ Zakah::Gap.new(reason: :before_history, subject: @depository, on: @day - 10) ], before.lines.sole.gaps
    assert_nil before.zakatable_total
    assert_equal usd(5000), @subject.on(@day - 10).lines.sole.value
  end

  test "a manual account with no opening anchor starts from an assumed zero" do
    tick(@depository)
    create_balance_with_flows(account: @depository, date: @day, start_balance: 0, end_balance: 300, cash_flow: 300)

    gaps = @subject.on(@day - 1).lines.sole.gaps

    assert_equal [ Zakah::Gap.new(reason: :before_history, subject: @depository, on: @day) ], gaps
  end

  test "a linked account's first row is worked back from the provider, so its zero counts" do
    connected = accounts(:connected)
    tick(connected)
    create_balance_with_flows(account: connected, date: @day, start_balance: 0, end_balance: 300, cash_flow: 300)

    line = @subject.on(@day - 1).lines.sole

    assert_equal usd(0), line.value
    assert_empty line.gaps
  end

  test "before history that doesn't start from zero, the account is unknown" do
    tick(@depository)
    create_balance(account: @depository, date: @day, balance: 500)

    result = @subject.on(@day - 1)

    assert_nil result.lines.sole.value
    assert_equal [ Zakah::Gap.new(reason: :before_history, subject: @depository, on: @day) ], result.lines.sole.gaps
    assert_nil result.zakatable_total
  end

  test "an account with no balance rows is unknown" do
    tick(@depository)

    gaps = @subject.on(@day).lines.sole.gaps

    assert_equal [ Zakah::Gap.new(reason: :no_balance_history, subject: @depository) ], gaps
  end

  test "a foreign balance converts at the day's rate" do
    account = eur_account
    tick(account)
    create_balance(account: account, date: @day, balance: 1000)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day, rate: 1.1)

    assert_equal usd(1100), @subject.on(@day).lines.sole.value
  end

  test "a missing rate leaves the account unknown, never zero or one to one" do
    account = eur_account
    tick(account)
    create_balance(account: account, date: @day, balance: 1000)

    result = @subject.on(@day)

    assert_nil result.lines.sole.value
    assert_equal [ Zakah::Gap.new(reason: :missing_fx_rate, subject: account, on: @day) ], result.lines.sole.gaps
    assert_nil result.zakatable_total

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day + 1, rate: 1.1)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 6, rate: 1.1)

    assert_nil @subject.on(@day).lines.sole.value
  end

  test "a foreign withdrawal sync dropped leaves the account unknown from its date, quiet days included" do
    tick(@depository)
    create_balance(account: @depository, date: @day - 2, balance: 5000)
    create_balance(account: @depository, date: @day - 1, balance: 5000)
    create_transaction(account: @depository, date: @day - 1, amount: 100, currency: "EUR")
    gap = Zakah::Gap.new(reason: :missing_fx_rate, subject: @depository, on: @day - 1)

    assert_equal usd(5000), @subject.on(@day - 2).lines.sole.value
    assert_empty @subject.on(@day - 2).lines.sole.gaps
    [ @day - 1, @day ].each do |day|
      result = @subject.on(day)
      assert_nil result.lines.sole.value
      assert_equal [ gap ], result.lines.sole.gaps
      assert_nil result.zakatable_total
    end

    walk = @subject.between(@day - 2, @day)
    assert_equal usd(5000), walk.fetch(@day - 2).zakatable_total
    assert_equal [ gap ], walk.fetch(@day).lines.sole.gaps
  end

  test "a foreign entry sync could convert isn't a gap" do
    tick(@depository)
    create_balance(account: @depository, date: @day - 2, balance: 5000)
    create_balance(account: @depository, date: @day - 1, balance: 5000)

    entry = create_transaction(account: @depository, date: @day - 1, amount: 100, currency: "EUR")
    rate = ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 4, rate: 1.1)
    assert_equal usd(5000), @subject.on(@day).lines.sole.value

    rate.destroy!
    entry.entryable.update_column(:extra, { "exchange_rate" => "1.1" })
    assert_equal usd(5000), @subject.on(@day).lines.sole.value

    entry.entryable.update_column(:extra, { "exchange_rate" => "0" })
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 1, rate: 1.1)
    assert_nil @subject.on(@day).lines.sole.value
  end

  test "a pending foreign entry isn't a gap" do
    tick(@depository)
    create_balance(account: @depository, date: @day - 2, balance: 5000)
    create_transaction(account: @depository, date: @day - 1, amount: 100, currency: "EUR",
                       entryable: Transaction.new(extra: { "simplefin" => { "pending" => true } }))

    assert_equal usd(5000), @subject.on(@day).lines.sole.value
  end

  test "a foreign entry dated after the walk's last day isn't a gap" do
    tick(@depository)
    create_balance(account: @depository, date: @day - 2, balance: 5000)
    create_transaction(account: @depository, date: @day - 1, amount: 100, currency: "EUR")

    assert_equal usd(5000), @subject.on(@day - 2).lines.sole.value
  end

  test "a family with no currency values in USD" do
    @user.family.update_column(:currency, nil)
    tick(@depository)
    create_balance(account: @depository, date: @day, balance: 5000)

    result = Zakah::NetWealth.new(@user.reload).on(@day)

    assert_equal usd(5000), result.lines.sole.value
    assert_equal usd(5000), result.zakatable_total
  end

  test "a lower-case account currency converts, an unknown one is a named gap" do
    account = eur_account
    tick(account)
    create_balance(account: account, date: @day, balance: 1000)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day, rate: 1.1)

    account.update_column(:currency, "eur")
    Balance.where(account: account).update_all(currency: "eur")
    assert_equal usd(1100), @subject.on(@day).lines.sole.value

    account.update_column(:currency, "XYZ")
    result = @subject.on(@day)
    assert_nil result.lines.sole.value
    assert_equal [ Zakah::Gap.new(reason: :unsupported_currency, subject: account) ], result.lines.sole.gaps
    assert_nil result.zakatable_total
  end

  test "an overdrawn account adds nothing to the total" do
    account = eur_account
    tick(@depository)
    tick(account)
    create_balance(account: @depository, date: @day, balance: -200)
    create_balance(account: account, date: @day, balance: 1000)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day, rate: 1)

    result = @subject.on(@day)

    assert_equal usd(1000), result.zakatable_total
    assert_equal usd(-200), result.lines.find { |line| line.account == @depository }.value
  end

  test "a revoked share drops the account" do
    member = users(:family_member)
    tick(@depository, user: member)
    create_balance(account: @depository, date: @day, balance: 5000)

    assert_equal 1, Zakah::NetWealth.new(member).on(@day).lines.size

    account_shares(:depository_shared_with_member).destroy!
    result = Zakah::NetWealth.new(member).on(@day)

    assert_empty result.lines
    assert_includes result.total_gaps, Zakah::NetWealth::NO_ACCOUNTS_CHOSEN
  end

  test "a disabled account drops out" do
    tick(@depository)
    create_balance(account: @depository, date: @day, balance: 5000)
    @depository.update_column(:status, "disabled")

    assert_empty @subject.on(@day).lines
  end

  test "the car is exempt" do
    tick(accounts(:vehicle))
    create_balance(account: accounts(:vehicle), date: @day, balance: 18000)

    line = @subject.on(@day).lines.sole

    assert_equal :vehicle, line.ruling_key
    assert_equal :exempt, line.treatment
  end

  test "trading counts the whole account once, not the imported cash on top" do
    inv = investment_with_holdings(kind: "trading")
    inv.update!(balance: 1000, cash_balance: 1000)

    result = @subject.on(@day)

    assert_equal usd(1000), result.lines.sole.value
    assert_equal usd(1000), result.zakatable_total
  end

  test "long-term shares count only their cash" do
    inv = investment_with_holdings(kind: "long_term_fixed")
    inv.update!(balance: 1000, cash_balance: 1000)

    line = @subject.on(@day).lines.sole

    assert_equal usd(400), line.value
    assert_equal :cash_only, line.treatment
  end

  test "foreign cash held as a holding is cash, counted once" do
    inv = investment_with_holdings(kind: "trading", eur_cash: 100)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day, rate: 1.2)

    assert_equal usd(1000), @subject.on(@day).lines.sole.value

    ZakahAccountSetting.find_by!(account: inv).update!(asset_kind: "long_term_fixed")

    assert_equal usd(520), @subject.on(@day).lines.sole.value
  end

  test "a holding the sync valued one to one makes the account unknown" do
    inv = investment_with_holdings(kind: "trading", eur_cash: 100)

    %w[trading long_term_fixed].each do |kind|
      ZakahAccountSetting.find_by!(account: inv).update!(asset_kind: kind)
      result = @subject.on(@day)

      assert_nil result.lines.sole.value
      assert_equal [ Zakah::Gap.new(reason: :missing_fx_rate, subject: inv, on: @day) ], result.lines.sole.gaps
      assert_nil result.zakatable_total
    end
  end

  test "a foreign security price with no rate makes the account unknown, though its holding looks domestic" do
    inv = investment_with_holdings(kind: "trading", earlier_row: true)
    Security::Price.create!(security: securities(:aapl), date: @day - 1, price: 200, currency: "EUR")
    gap = Zakah::Gap.new(reason: :missing_fx_rate, subject: inv, on: @day - 1)

    assert_equal usd(1000), @subject.on(@day - 2).lines.sole.value
    assert_empty @subject.on(@day - 2).lines.sole.gaps

    %w[trading long_term_fixed].each do |kind|
      ZakahAccountSetting.find_by!(account: inv).update!(asset_kind: kind)
      result = @subject.on(@day)

      assert_nil result.lines.sole.value
      assert_equal [ gap ], result.lines.sole.gaps
      assert_nil result.zakatable_total
    end

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 3, rate: 1.1)
    assert_empty @subject.on(@day).lines.sole.gaps
  end

  test "a foreign price dated before the first row is no gap" do
    investment_with_holdings(kind: "trading", earlier_row: true)
    Security::Price.create!(security: securities(:aapl), date: @day - 3, price: 200, currency: "EUR")

    assert_empty @subject.on(@day).lines.sole.gaps
  end

  test "a trade is the only record in another currency" do
    inv = investment_with_holdings(kind: "trading", earlier_row: true)
    entry = create_trade(securities(:aapl), account: inv, qty: 3, date: @day - 1, price: 200, currency: "EUR")
    gap = Zakah::Gap.new(reason: :missing_fx_rate, subject: inv, on: @day - 1)

    %w[trading long_term_fixed].each do |kind|
      ZakahAccountSetting.find_by!(account: inv).update!(asset_kind: kind)

      assert_equal [ gap ], @subject.on(@day).lines.sole.gaps
    end

    entry.update_column(:currency, "USD")
    assert_equal [ gap ], @subject.on(@day).lines.sole.gaps

    entry.entryable.update_column(:qty, 0)
    assert_empty @subject.on(@day).lines.sole.gaps
  end

  test "between matches on for an investment whose row predates the range" do
    inv = investment_with_holdings(kind: "long_term_fixed", eur_cash: 100, date: @day - 2)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 2, rate: 1.1)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day, rate: 1.2)

    results = @subject.between(@day, @day + 6)

    (0..5).each do |offset|
      line = results.fetch(@day + offset).lines.sole
      assert_equal usd(520), line.value
      assert_empty line.gaps
    end
    last = results.fetch(@day + 6).lines.sole
    assert_nil last.value
    assert_equal [ Zakah::Gap.new(reason: :missing_fx_rate, subject: inv, on: @day + 6) ], last.gaps
    results.each { |day, breakdown| assert_equal @subject.on(day), breakdown }
  end

  test "negative cash leaves long-term shares unknown" do
    inv = investment_with_holdings(kind: "long_term_fixed", balance: 500, cash: -100)

    assert_equal [ Zakah::Gap.new(reason: :negative_cash, subject: inv, on: @day) ], @subject.on(@day).lines.sole.gaps

    ZakahAccountSetting.find_by!(account: inv).update!(asset_kind: "trading")
    line = @subject.on(@day).lines.sole

    assert_equal usd(500), line.value
    assert_empty line.gaps
  end

  test "a mutual fund counts its market value" do
    investment_with_holdings(kind: "mutual_fund")

    assert_equal usd(1000), @subject.on(@day).lines.sole.value
  end

  test "a retirement plan needs review even if tagged trading" do
    inv = investment_with_holdings(kind: "trading")
    inv.accountable.update!(subtype: "401k")

    result = @subject.on(@day)
    line = result.lines.sole

    assert_equal :pension, line.ruling_key
    assert_equal :review, line.treatment
    assert_equal usd(1000), line.value
    assert_equal [ Zakah::Gap.new(reason: :needs_review, subject: inv) ], line.gaps
    assert_nil result.zakatable_total
    assert_equal 0, result.lines_missing(:missing_asset_kind)
  end

  test "crypto needs review" do
    crypto = accounts(:crypto)
    tick(crypto)
    create_balance(account: crypto, date: @day, balance: 10000)

    line = @subject.on(@day).lines.sole

    assert_equal :crypto, line.ruling_key
    assert_equal [ Zakah::Gap.new(reason: :needs_review, subject: crypto) ], line.gaps
  end

  test "an investment with no kind waits for one, an unknown kind can't be counted" do
    inv = investment_with_holdings(kind: nil)
    result = @subject.on(@day)

    assert_equal [ Zakah::Gap.new(reason: :missing_asset_kind, subject: inv) ], result.lines.sole.gaps
    assert_equal 1, result.lines_missing(:missing_asset_kind)

    ZakahAccountSetting.find_by!(account: inv).update!(asset_kind: "unknown")
    result = @subject.on(@day)

    assert_equal [ Zakah::Gap.new(reason: :unclassified_asset, subject: inv) ], result.lines.sole.gaps
    assert_equal 0, result.lines_missing(:missing_asset_kind)
  end

  test "land for resale counts, the home doesn't" do
    property = accounts(:property)
    setting = tick(property, asset_kind: "for_resale")
    create_balance(account: property, date: @day, balance: 550000)

    assert_equal :market_value, @subject.on(@day).lines.sole.treatment
    assert_equal usd(550000), @subject.on(@day).zakatable_total

    setting.update!(asset_kind: "not_for_resale")
    result = @subject.on(@day)

    assert_equal :exempt, result.lines.sole.treatment
    assert_equal usd(550000), result.lines.sole.value
    assert_equal usd(0), result.zakatable_total
    assert_empty result.total_gaps
  end

  test "an exempt asset's missing rate doesn't hide the total" do
    account = @user.family.accounts.create!(owner: @user, name: "Euro home", currency: "EUR", balance: 0, accountable: Property.new)
    tick(account, asset_kind: "not_for_resale")
    create_balance(account: account, date: @day, balance: 1000)

    result = @subject.on(@day)

    assert_equal [ Zakah::Gap.new(reason: :missing_fx_rate, subject: account, on: @day) ], result.lines.sole.gaps
    assert_empty result.total_gaps
    assert_equal usd(0), result.zakatable_total
  end

  test "savings gold waits for its weight, worn jewelry is exempt, other can't be counted" do
    other = accounts(:other_asset)
    setting = tick(other, asset_kind: "savings_gold")
    create_balance(account: other, date: @day, balance: 550)

    assert_equal [ Zakah::Gap.new(reason: :needs_gold_weight, subject: other) ], @subject.on(@day).lines.sole.gaps

    setting.update!(asset_kind: "worn_jewelry")
    line = @subject.on(@day).lines.sole
    assert_equal :exempt, line.treatment
    assert_empty line.gaps

    setting.update!(asset_kind: "other")
    assert_equal [ Zakah::Gap.new(reason: :unclassified_asset, subject: other) ], @subject.on(@day).lines.sole.gaps
  end

  test "a ticked liability isn't read yet" do
    tick(accounts(:credit_card))

    result = @subject.on(@day)

    assert_empty result.lines
    assert_equal usd(0), result.zakatable_total
  end

  test "between has one key per day" do
    from = Date.new(2026, 1, 1)
    results = @subject.between(from, from + 2)

    assert_equal [ from, from + 1, from + 2 ], results.keys
    (from..from + 2).each { |day| assert_equal @subject.on(day), results.fetch(day) }
  end

  test "between matches on for every day" do
    account = eur_account
    tick(account)
    create_balance(account: account, date: @day - 3, balance: 1000)
    create_balance(account: account, date: @day + 2, balance: 2000)
    [ [ -1, 1.1 ], [ 1, 1.2 ], [ 3, 1.3 ] ].each do |offset, rate|
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day + offset, rate: rate)
    end

    results = @subject.between(@day, @day + 4)

    (@day..@day + 4).each { |day| assert_equal @subject.on(day), results.fetch(day) }
    assert_equal usd(1100), results.fetch(@day).zakatable_total
    assert_equal usd(2400), results.fetch(@day + 2).zakatable_total
    assert_equal usd(2600), results.fetch(@day + 4).zakatable_total
  end

  test "a walk costs the same queries as one day and never asks the provider" do
    account = eur_account
    tick(@depository)
    tick(account)
    create_balance(account: @depository, date: @day - 5, balance: 5000)
    create_balance(account: account, date: @day - 5, balance: 1000)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 5, rate: 1.1)
    create_transaction(account: @depository, date: @day - 4, amount: 10, currency: "EUR")
    inv = investment_with_holdings(kind: "trading", earlier_row: true)
    create_trade(securities(:aapl), account: inv, qty: 1, date: @day - 3, price: 100, currency: "EUR")
    Security::Price.create!(security: securities(:aapl), date: @day - 1, price: 200, currency: "EUR")
    @subject.between(@day, @day)
    ExchangeRate.expects(:find_or_fetch_rate).never

    one_day = ActiveRecord::Base.uncached { capture_sql_queries { @subject.between(@day, @day) }.size }
    month = ActiveRecord::Base.uncached { capture_sql_queries { @subject.between(@day, @day + 30) }.size }

    assert_equal one_day, month
  end

  test "rules default to the user's madhab" do
    assert_kind_of Zakah::Madhabs::Islamweb, Zakah::NetWealth.new(@user).rules

    ZakahSetting.create!(user: @user)
    assert_kind_of Zakah::Madhabs::Islamweb, Zakah::NetWealth.new(@user).rules
    assert_no_difference("ZakahSetting.count") { Zakah::NetWealth.new(@user).on(@day) }
  end

  test "an unknown ruling value raises" do
    rules = OpenStruct.new(assets: { depository: Zakah::Ruling.new(value: :bogus, sources: []) },
                           debts: Zakah::Madhabs::Islamweb.new.debts)
    tick(@depository)
    create_balance(account: @depository, date: @day, balance: 5000)

    assert_raises(ArgumentError) { Zakah::NetWealth.new(@user, rules: rules).on(@day) }
  end

  private
    # A ticked investment (USD, no subtype) with a row of 1000 / 400 cash on
    # the date and an `aapl` holding worth 600 USD (480 with eur_cash).
    def investment_with_holdings(kind:, eur_cash: nil, earlier_row: false, date: @day, balance: 1000, cash: 400)
      inv = accounts(:investment)
      tick(inv, asset_kind: kind)
      create_balance(account: inv, date: date - 2, balance: balance, cash_balance: cash) if earlier_row
      create_balance(account: inv, date: date, balance: balance, cash_balance: cash)
      aapl = eur_cash ? 480 : 600
      Holding.create!(account: inv, security: securities(:aapl), date: date, qty: 1, price: aapl, amount: aapl, currency: "USD")
      if eur_cash
        Holding.create!(account: inv, security: Security.cash_for(inv, currency: "EUR"), date: date, qty: eur_cash,
                        price: 1, amount: eur_cash, currency: "EUR")
      end
      inv
    end

    def usd(amount) = Money.new(amount, "USD")

    def tick(account, user: @user, **attrs)
      ZakahAccountSetting.create!(user: user, account: account, included: true, **attrs)
    end

    def eur_account
      @user.family.accounts.create!(owner: @user, name: "Euro savings", currency: "EUR", balance: 0, accountable: Depository.new)
    end
end
