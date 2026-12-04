require "test_helper"

class Zakah::PriceHistoryTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include BalanceTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @currency = @family.primary_currency_code
    @today = Date.new(2026, 12, 4)
    @recent_start = @today - 1.year
    @lookback = Zakah::Rates::LOOKBACK_DAYS
    Balance.delete_all
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
  end

  test "a hawl start in 1900 only adds a lookback window for the missing start-date FX" do
    start_on = Date.new(1900, 1, 1)
    account = accounts(:depository)
    account.update_columns(currency: "EUR")
    ZakahAccountSetting.create!(user: @user, account: account, included: true)
    create_balance(account: account, date: start_on, balance: 500)
    create_balance(account: account, date: @today, balance: 500)
    rate("EUR", @today)

    assert_imports([ recent_import("XAU"), recent_import("XAG"), [ "EUR", @currency, start_on - @lookback, start_on ] ]) do
      assert history(hawl_start_on: start_on).import_if_missing
    end
  end

  test "an excluded account's foreign currency does not trigger imports" do
    account = accounts(:depository)
    account.update_columns(currency: "EUR")
    ZakahAccountSetting.create!(user: @user, account: account, included: false)
    create_balance(account: account, date: @today, balance: 500)
    cover_metals

    assert_not history.missing?
    assert_no_enqueued_jobs { assert_not history.import_if_missing }
  end

  test "a holding in a ticked account needs FX on the carried balance date" do
    account = accounts(:investment)
    row_date = @today - 10
    ZakahAccountSetting.create!(user: @user, account: account, included: true, asset_kind: "trading")
    create_balance(account: account, date: row_date, balance: 500)
    Holding.create!(account: account, security: securities(:aapl), date: row_date, qty: 1, price: 100, amount: 100, currency: "GBP")
    cover_metals
    rate("GBP", @today)

    assert_imports([ recent_import("GBP") ]) { assert history.import_if_missing }
    rate("GBP", row_date - @lookback)
    assert_not history.missing?
  end

  test "foreign cash in a cash-only account needs both currency targets" do
    account = accounts(:investment)
    row_date = @today - 10
    account.update_columns(currency: "EUR")
    ZakahAccountSetting.create!(user: @user, account: account, included: true, asset_kind: "long_term_fixed")
    create_balance(account: account, date: row_date, balance: 500)
    Holding.create!(account: account, security: Security.cash_for(account, currency: "GBP"), date: row_date,
                    qty: 100, price: 1, amount: 100, currency: "GBP")
    cover_metals
    rate("EUR", @today)
    rate("GBP", row_date)

    subject = history
    assert_imports([ recent_import("GBP", "EUR"), recent_import("GBP") ]) { assert subject.import_if_missing }

    ExchangeRate.create!(from_currency: "GBP", to_currency: "EUR", date: row_date, rate: 2)
    assert subject.missing?
    rate("GBP", @today)
    assert_not subject.missing?
  end

  test "no rates at all is missing, and the page queues one import" do
    subject = history

    assert subject.missing?
    assert_imports([ recent_import("XAU"), recent_import("XAG") ]) do
      assert subject.import_if_missing
    end
    assert subject.importing?

    assert_no_enqueued_jobs { assert history.import_if_missing }
  end

  test "rates near both ends of the range for every pair are not missing" do
    subject = history
    %w[XAU XAG].each do |code|
      rate(code, @recent_start)
      rate(code, @today - @lookback)
    end

    assert_not subject.missing?
    assert_no_enqueued_jobs { assert_not subject.import_if_missing }
  end

  test "a pair that stops too early, or starts too late, is missing" do
    subject = history
    rate("XAU", @recent_start - @lookback)
    rate("XAU", @today)
    rate("XAG", @recent_start - @lookback)
    rate("XAG", @today - @lookback - 1)

    assert subject.missing?

    rate("XAG", @today)
    assert_not subject.missing?

    ExchangeRate.where(from_currency: "XAU", date: @recent_start - @lookback).delete_all
    rate("XAU", @recent_start + 1)
    assert subject.missing?
  end

  test "rates at both ends do not cover a gap on the anniversary" do
    valued_on = @today - 40
    subject = history(valued_on: valued_on)
    cover_metals
    rate("XAU", valued_on - @lookback)
    rate("XAG", valued_on - @lookback - 1)
    rate("XAG", valued_on + 1)

    assert_imports([ recent_import("XAG") ]) { assert subject.import_if_missing }
    rate("XAG", valued_on - @lookback)
    assert_not subject.missing?
  end

  test "an anniversary earlier than the recent window gets its own metal quotes" do
    valued_on = @today - 2.years
    assert_imports([ recent_import("XAU"), recent_import("XAG") ]) { assert history.import_if_missing }

    expected = %w[XAU XAG].map { |code| [ code, @currency, valued_on - @lookback, valued_on ] }
    assert_imports(expected) { assert history(valued_on: valued_on).import_if_missing }
  end

  test "one user's pending pair does not block another user's missing pair" do
    member = users(:family_member)
    { @user => [ accounts(:depository), "EUR" ], member => [ accounts(:investment), "GBP" ] }.each do |user, (account, code)|
      account.update_columns(owner_id: user.id, currency: code)
      ZakahAccountSetting.create!(user: user, account: account, included: true)
      create_balance(account: account, date: @today, balance: 500)
    end
    cover_metals

    assert_imports([ recent_import("EUR") ]) { assert history.import_if_missing }
    member_history = history(user: member)
    assert_not member_history.importing?
    # The investment fixture's USD holdings also need USD into the account's GBP.
    assert_imports([ recent_import("GBP"), recent_import("USD", "GBP") ]) { assert member_history.import_if_missing }
    assert member_history.importing?
  end

  test "after an import that couldn't fill the range, the page waits before trying again" do
    subject = history
    ExchangeRate.stubs(:import_provider_rates).returns(0)
    perform_enqueued_jobs(only: Zakah::PriceHistoryImportJob) { subject.import_if_missing }

    assert_no_enqueued_jobs { assert_not subject.import_if_missing }
    assert_not subject.importing?
  end

  test "queue rejection or an enqueue exception releases pending and retry markers" do
    Zakah::PriceHistoryImportJob.expects(:perform_later).times(3)
      .returns(false).then.raises(ActiveJob::EnqueueError).then.returns(Zakah::PriceHistoryImportJob.new)

    2.times do
      assert_not history.import_if_missing
      assert_not history.importing?
    end
    assert history.import_if_missing
    assert history.importing?
  end

  private
    def history(user: @user, **dates)
      Zakah::PriceHistory.new(Zakah::NetWealth.new(user), today: @today, **dates)
    end

    def rate(code, date) = ExchangeRate.create!(from_currency: code, to_currency: @currency, date: date, rate: 2)

    def recent_import(from, to = @currency) = [ from, to, @recent_start - @lookback, @today ]

    def cover_metals
      %w[XAU XAG].each do |code|
        rate(code, @recent_start)
        rate(code, @today)
      end
    end

    def assert_imports(expected, &block)
      args_match = ->(args) do
        family, imports = args
        family == @family && imports.map { |request| request.values_at(:from, :to, :start_date, :end_date) }.sort == expected.sort
      end
      assert_enqueued_with(job: Zakah::PriceHistoryImportJob, args: args_match, &block)
    end
end
