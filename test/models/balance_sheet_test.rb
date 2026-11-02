require "test_helper"

class BalanceSheetTest < ActiveSupport::TestCase
  include BalanceTestHelper

  setup do
    @family = families(:empty)
  end

  test "calculates total assets" do
    assert_equal 0, BalanceSheet.new(@family).assets.total

    create_account(balance: 1000, accountable: Depository.new)
    create_account(balance: 5000, accountable: OtherAsset.new)
    create_account(balance: 10000, accountable: CreditCard.new) # ignored

    assert_equal 1000 + 5000, BalanceSheet.new(@family).assets.total
  end

  test "calculates total liabilities" do
    assert_equal 0, BalanceSheet.new(@family).liabilities.total

    create_account(balance: 1000, accountable: CreditCard.new)
    create_account(balance: 5000, accountable: OtherLiability.new)
    create_account(balance: 10000, accountable: Depository.new) # ignored

    assert_equal 1000 + 5000, BalanceSheet.new(@family).liabilities.total
  end

  test "calculates net worth" do
    assert_equal 0, BalanceSheet.new(@family).net_worth

    create_account(balance: 1000, accountable: CreditCard.new)
    create_account(balance: 50000, accountable: Depository.new)

    assert_equal 50000 - 1000, BalanceSheet.new(@family).net_worth
  end

  # Counted at 1, ¥1,000,000 added $1,000,000 to net worth (#3640).
  test "an account in a currency with no rate at all is left out of totals" do
    ExchangeRate.stubs(:provider).returns(nil)
    create_account(balance: 50000, accountable: Depository.new)
    create_account(balance: 1_000_000, currency: "JPY", accountable: Depository.new)

    assert_equal 50000, BalanceSheet.new(@family).net_worth
    assert_equal 50000, BalanceSheet.new(@family).assets.total
  end

  test "an account converts at the latest stored rate however old" do
    ExchangeRate.stubs(:provider).returns(nil)
    ExchangeRate.create!(from_currency: "JPY", to_currency: "USD", date: 60.days.ago.to_date, rate: 0.007)
    create_account(balance: 50000, accountable: Depository.new)
    create_account(balance: 1_000_000, currency: "JPY", accountable: Depository.new)

    assert_equal 57000, BalanceSheet.new(@family).net_worth
  end

  test "disabled accounts do not affect totals" do
    create_account(balance: 1000, accountable: CreditCard.new)
    create_account(balance: 10000, accountable: Depository.new)

    other_liability = create_account(balance: 5000, accountable: OtherLiability.new)
    other_liability.disable!

    assert_equal 10000 - 1000, BalanceSheet.new(@family).net_worth
    assert_equal 10000, BalanceSheet.new(@family).assets.total
    assert_equal 1000, BalanceSheet.new(@family).liabilities.total
  end

  test "excluded accounts do not affect totals" do
    create_account(balance: 1000, accountable: CreditCard.new)
    create_account(balance: 10000, accountable: Depository.new)

    excluded_asset = create_account(balance: 5000, accountable: Depository.new)
    excluded_asset.update!(exclude_from_reports: true)

    assert_equal 10000 - 1000, BalanceSheet.new(@family).net_worth
    assert_equal 10000, BalanceSheet.new(@family).assets.total
    assert_equal 1000, BalanceSheet.new(@family).liabilities.total
  end

  test "excluded accounts still have their own balance in account groups" do
    create_account(balance: 1000, accountable: Depository.new)
    excluded_asset = create_account(balance: 5000, accountable: Depository.new)
    excluded_asset.update!(exclude_from_reports: true)

    asset_groups = BalanceSheet.new(@family).assets.account_groups
    depository_group = asset_groups.find { |ag| ag.name == Depository.display_name }

    assert_equal 1000, depository_group.total
    assert depository_group.accounts.any?(&:exclude_from_reports?)
  end

  test "net worth series preserves disabled history without carrying it into current totals" do
    period = Period.custom(start_date: Date.current - 1.day, end_date: Date.current)
    active_account = create_account(balance: 20_000, accountable: Depository.new)
    disabled_account = create_account(balance: 0, accountable: Depository.new)
    pending_deletion_account = create_account(balance: 0, accountable: Depository.new)
    disabled_account.disable!
    pending_deletion_account.mark_for_deletion!

    assert_not_nil disabled_account.reload.disabled_at

    create_balance(account: active_account, date: period.start_date, balance: 10_000)
    create_balance(account: active_account, date: period.end_date, balance: 20_000)
    create_balance(account: disabled_account, date: period.start_date, balance: 20_000)
    create_balance(account: disabled_account, date: period.end_date, balance: 10_000)
    create_balance(account: pending_deletion_account, date: period.start_date, balance: 40_000)
    create_balance(account: pending_deletion_account, date: period.end_date, balance: 80_000)

    series = BalanceSheet.new(@family).net_worth_series(period: period)
    values_by_date = series.values.index_by(&:date)

    assert_equal 30_000, values_by_date.fetch(period.start_date).value.amount
    assert_equal 20_000, BalanceSheet.new(@family).net_worth
    assert_equal BalanceSheet.new(@family).net_worth, values_by_date.fetch(period.end_date).value.amount
  end

  # A failed delete restores the account to disabled. Its history must still
  # stop where it was disabled, not run on to the failure.
  test "a failed destroy of a disabled account keeps its net worth cutoff" do
    period = Period.custom(start_date: Date.current - 3.days, end_date: Date.current)
    active_account = create_account(balance: 1_000, accountable: Depository.new)
    disabled_account = create_account(balance: 0, accountable: Depository.new)
    create_balance(account: active_account, date: period.start_date, balance: 1_000)
    create_balance(account: active_account, date: period.end_date, balance: 1_000)
    create_balance(account: disabled_account, date: period.start_date, balance: 20_000)
    disabled_account.update_columns(status: "disabled", disabled_at: 10.days.ago)

    start_value = -> { BalanceSheet.new(@family).net_worth_series(period: period).values.index_by(&:date).fetch(period.start_date).value.amount }
    assert_equal 1_000, start_value.call

    disabled_account.mark_for_deletion!
    disabled_account.stubs(:cleanup_transfers).raises(StandardError, "destroy failed")
    assert_raises(StandardError) { disabled_account.destroy }
    assert disabled_account.reload.disabled?
    Rails.cache.clear

    assert_equal 1_000, start_value.call
  end

  # An active account can still carry a disabled_at from being disabled and
  # enabled again before enable cleared it. A failed delete must not turn that
  # stale date into its cutoff and drop the stretch in which it was active.
  test "a failed destroy of an active account with a stale disabled_at keeps its history" do
    period = Period.custom(start_date: Date.current - 3.days, end_date: Date.current)
    other_account = create_account(balance: 1_000, accountable: Depository.new)
    deleted_account = create_account(balance: 20_000, accountable: Depository.new)
    create_balance(account: other_account, date: period.start_date, balance: 1_000)
    create_balance(account: other_account, date: period.end_date, balance: 1_000)
    create_balance(account: deleted_account, date: period.start_date, balance: 20_000)
    deleted_account.update_columns(status: "active", disabled_at: 10.days.ago)

    start_value = -> { BalanceSheet.new(@family).net_worth_series(period: period).values.index_by(&:date).fetch(period.start_date).value.amount }
    before = start_value.call
    assert_equal 21_000, before

    deleted_account.reload.mark_for_deletion!
    deleted_account.stubs(:cleanup_transfers).raises(StandardError, "destroy failed")
    assert_raises(StandardError) { deleted_account.destroy }
    assert deleted_account.reload.disabled?
    Rails.cache.clear

    assert_equal before, start_value.call
  end

  test "historical account scope respects shared-account finance settings" do
    member = users(:new_email)
    included_account = create_account(balance: 0, accountable: Depository.new)
    excluded_account = create_account(balance: 0, accountable: Depository.new)

    included_account.disable!
    excluded_account.disable!
    included_account.share_with!(member, include_in_finances: true)
    excluded_account.share_with!(member, include_in_finances: false)

    account_ids = BalanceSheet::HistoricalAccountScope.new(@family, user: member).account_ids

    assert_includes account_ids, included_account.id
    assert_not_includes account_ids, excluded_account.id
  end

  test "group totals skip shared accounts not included in the member's finances" do
    member = users(:new_email)
    included_account = create_account(balance: 1000, accountable: Depository.new)
    excluded_account = create_account(balance: 2000, accountable: Depository.new)
    included_account.share_with!(member, include_in_finances: true)
    excluded_account.share_with!(member, include_in_finances: false)

    assets = BalanceSheet.new(@family, user: member).assets
    depository_group = assets.account_groups.find { |ag| ag.name == Depository.display_name }

    assert_includes depository_group.accounts.map(&:id), excluded_account.id
    assert_equal 1000, depository_group.total
    assert_equal assets.total, assets.account_groups.sum(&:total)
  end

  test "calculates asset group totals" do
    create_account(balance: 1000, accountable: Depository.new)
    create_account(balance: 2000, accountable: Depository.new)
    create_account(balance: 3000, accountable: Investment.new)
    create_account(balance: 5000, accountable: OtherAsset.new)
    create_account(balance: 10000, accountable: CreditCard.new) # ignored

    asset_groups = BalanceSheet.new(@family).assets.account_groups

    assert_equal 3, asset_groups.size
    assert_equal 1000 + 2000, asset_groups.find { |ag| ag.name == Depository.display_name }.total
    assert_equal 3000, asset_groups.find { |ag| ag.name == Investment.display_name }.total
    assert_equal 5000, asset_groups.find { |ag| ag.name == OtherAsset.display_name }.total
  end

  test "calculates liability group totals" do
    create_account(balance: 1000, accountable: CreditCard.new)
    create_account(balance: 2000, accountable: CreditCard.new)
    create_account(balance: 3000, accountable: OtherLiability.new)
    create_account(balance: 5000, accountable: OtherLiability.new)
    create_account(balance: 10000, accountable: Depository.new) # ignored

    liability_groups = BalanceSheet.new(@family).liabilities.account_groups

    assert_equal 2, liability_groups.size
    assert_equal 1000 + 2000, liability_groups.find { |ag| ag.name == CreditCard.display_name }.total
    assert_equal 3000 + 5000, liability_groups.find { |ag| ag.name == OtherLiability.display_name }.total
  end

  test "sorts accounts alphabetically ignoring case" do
    user = users(:empty)
    user.update!(default_account_order: "name_asc")
    create_account(name: "cherry", balance: 0, accountable: Depository.new, owner: user)
    create_account(name: "Banana", balance: 0, accountable: Depository.new, owner: user)
    create_account(name: "apple", balance: 0, accountable: Depository.new, owner: user)

    names = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:name)

    assert_equal %w[apple Banana cherry], names
  end

  # The sidebar reads names through NameSortKey, so an accented or spelled-out
  # letter sits with its letter rather than after "z".
  test "sorts an accented name with its letter" do
    user = users(:empty)
    user.update!(default_account_order: "name_asc")
    %w[Zulu écu Æble Bravo].each do |name|
      create_account(name: name, balance: 0, accountable: Depository.new, owner: user)
    end

    names = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:name)

    assert_equal %w[Æble Bravo écu Zulu], names
  end

  # The column allows NULL although the model validates presence; such a
  # balance sorts as 0 rather than failing the page.
  test "sorts an account with no balance as zero" do
    user = users(:empty)
    user.update!(default_account_order: "balance_asc")
    create_account(name: "Small", balance: 1, accountable: Depository.new, owner: user)
    create_account(name: "Empty", balance: 100, accountable: Depository.new, owner: user).update_column(:balance, nil)

    names = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:name)

    assert_equal %w[Empty Small], names
  end

  test "sorts accounts by balance converted to the family currency" do
    user = users(:empty)
    user.update!(default_account_order: "balance_desc")
    ExchangeRate.stubs(:rates_for).returns({ "EUR" => 2 })
    create_account(name: "Dollars", balance: 150, currency: "USD", accountable: Depository.new, owner: user)
    create_account(name: "Euros", balance: 100, currency: "EUR", accountable: Depository.new, owner: user)

    names = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:name)

    assert_equal %w[Euros Dollars], names
  end

  test "sorts by balance across family-currency and fractionally converted accounts" do
    user = users(:empty)
    ExchangeRate.stubs(:rates_for).returns({ "EUR" => BigDecimal("1.55") })
    create_account(name: "Low", balance: 150, currency: "USD", accountable: Depository.new, owner: user)
    create_account(name: "Euros", balance: 100, currency: "EUR", accountable: Depository.new, owner: user)
    create_account(name: "High", balance: 160, currency: "USD", accountable: Depository.new, owner: user)

    user.update!(default_account_order: "balance_asc")
    names = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:name)
    assert_equal %w[Low Euros High], names

    user.update!(default_account_order: "balance_desc")
    names = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:name)
    assert_equal %w[High Euros Low], names
  end

  test "breaks balance and name ties by id so the order stays fixed" do
    user = users(:empty)
    accounts = 3.times.map do
      create_account(name: "Same", balance: 100, accountable: Depository.new, owner: user)
    end
    expected = accounts.map(&:id).sort

    %w[name_asc balance_asc].each do |order|
      user.update!(default_account_order: order)
      ids = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:id)
      assert_equal expected, ids, "#{order} should tie-break by id"
    end

    %w[name_desc balance_desc].each do |order|
      user.update!(default_account_order: order)
      ids = BalanceSheet.new(@family, user: user).assets.account_groups.first.accounts.map(&:id)
      assert_equal expected.reverse, ids, "#{order} should tie-break by id"
    end
  end

  test "sorts accounts in the user's manual order, new accounts last alphabetically" do
    user = users(:empty)
    user.update!(default_account_order: "manual")
    checking = create_account(name: "Checking", balance: 0, accountable: Depository.new, owner: user)
    savings = create_account(name: "Savings", balance: 0, accountable: Depository.new, owner: user)
    create_account(name: "Brokerage", balance: 0, accountable: Depository.new, owner: user)
    create_account(name: "Another", balance: 0, accountable: Depository.new, owner: user)
    card = create_account(name: "Card", balance: 0, accountable: CreditCard.new, owner: user)

    user.update_manual_account_order("depository", [ savings.id, checking.id ])
    user.update_manual_account_order("credit_card", [ card.id ])

    balance_sheet = BalanceSheet.new(@family, user: user)

    assert_equal %w[Savings Checking Another Brokerage], balance_sheet.assets.account_groups.first.accounts.map(&:name)
    assert_equal %w[Card], balance_sheet.liabilities.account_groups.first.accounts.map(&:name)
  end

  test "net cash defaults to spendable deposits minus credit cards, or uses the chosen deposits and cards" do
    checking = create_account(name: "Checking", balance: 3000, accountable: Depository.new(subtype: "checking"))
    create_account(name: "Unset", balance: 200, accountable: Depository.new(subtype: ""))
    cd = create_account(name: "CD", balance: 9000, accountable: Depository.new(subtype: "cd"))
    create_account(name: "Card", balance: 500, accountable: CreditCard.new)
    loan = create_account(name: "Loan", balance: 100_000, accountable: Loan.new)

    balance_sheet = BalanceSheet.new(@family)
    default_accounts = balance_sheet.net_cash_accounts
    assert_equal %w[Checking Unset Card], default_accounts.map(&:name)
    assert_equal Money.new(2700, "USD"), balance_sheet.net_cash(default_accounts)

    chosen_accounts = balance_sheet.net_cash_accounts(account_ids: [ checking.id, cd.id, loan.id ])
    assert_equal %w[CD Checking], chosen_accounts.map(&:name)
    assert_equal Money.new(12_000, "USD"), balance_sheet.net_cash(chosen_accounts)
    assert_empty balance_sheet.net_cash_accounts(account_ids: [])
  end

  test "reports in a requested currency, converting balances at today's rate" do
    create_account(balance: 1000, accountable: Depository.new)
    create_account(balance: 400, accountable: CreditCard.new)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.5)

    balance_sheet = BalanceSheet.new(@family, currency: "EUR")

    assert_equal "EUR", balance_sheet.currency
    assert_equal 500, balance_sheet.assets.total
    assert_equal 200, balance_sheet.liabilities.total
    assert_equal Money.new(300, "EUR"), balance_sheet.net_worth_money
    assert_equal "EUR", balance_sheet.assets.account_groups.first.currency
  end

  test "a net worth series cached before the rates arrived is rebuilt once they do" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    period = Period.custom(start_date: 2.days.ago.to_date, end_date: Date.current)
    account = create_account(balance: 1000, accountable: Depository.new)
    (period.start_date..period.end_date).each { |date| create_balance(account: account, date: date, balance: 1000) }
    end_value = -> { BalanceSheet.new(@family, currency: "EUR").net_worth_series(period: period).values.index_by(&:date).fetch(period.end_date).value.amount }
    cached_at = Time.current.change(usec: 100_000)

    # Another rate lands just before the series is cached, and the missing ones
    # within the same second after: the cache must still tell them apart.
    travel_to(cached_at, with_usec: true) do
      ExchangeRate.create!(from_currency: "GBP", to_currency: "EUR", date: Date.current, rate: 1.1)
      assert_equal 0, end_value.call, "precondition: without a USD rate the account is left out"
    end

    travel_to(cached_at + 0.5.seconds, with_usec: true) do
      (period.start_date..period.end_date).each do |date|
        ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: date, rate: 0.5)
      end

      assert_equal 500, end_value.call
    end
  end

  test "an unknown requested currency falls back to the family's" do
    assert_equal @family.currency, BalanceSheet.new(@family, currency: "not-a-currency").currency
  end

  private
    def create_account(attributes = {})
      account = @family.accounts.create! name: "Test", currency: "USD", **attributes
      account
    end
end
