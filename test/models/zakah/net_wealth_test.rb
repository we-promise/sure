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

  test "an asset type not built yet makes the total unknown" do
    tick(accounts(:vehicle))
    create_balance(account: accounts(:vehicle), date: @day, balance: 18000)

    result = @subject.on(@day)

    assert_equal [ Zakah::Gap.new(reason: :not_built, subject: accounts(:vehicle)) ], result.total_gaps
    assert_nil result.zakatable_total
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
    def usd(amount) = Money.new(amount, "USD")

    def tick(account, user: @user, **attrs)
      ZakahAccountSetting.create!(user: user, account: account, included: true, **attrs)
    end

    def eur_account
      @user.family.accounts.create!(owner: @user, name: "Euro savings", currency: "EUR", balance: 0, accountable: Depository.new)
    end
end
