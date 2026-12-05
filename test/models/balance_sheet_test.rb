require "test_helper"

class BalanceSheetTest < ActiveSupport::TestCase
  include BalanceTestHelper
  include LedgerTestingHelper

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

  # An account's cached balance and its own history can disagree. The balance
  # sheet read only the cache, so an account whose cache was never refreshed
  # disappeared from `assets.current` while its own series kept counting it —
  # the §5 contradiction in the MoneyMoney analysis (3 197.46 against
  # 473 197.46, a 350 000 property and a 120 000 loan both missing).
  test "an account with a current anchor is reported at the anchor, not its stale cache" do
    property = create_account(name: "Haus", balance: 0, accountable: Property.new)
    property.entries.create!(
      name: "Valuation", date: Date.current, amount: 350_000, currency: property.currency,
      entryable: Valuation.new(kind: "current_anchor")
    )

    sheet = BalanceSheet.new(@family.reload)

    assert_equal 0, property.reload.balance, "the cache is what the bug was about"
    assert_equal 350_000, sheet.assets.total
    assert_equal 350_000, sheet.net_worth
  end

  # The §5 shape from the MoneyMoney analysis, as production has it: a property
  # valued by a plain valuation (no `current_anchor`, no provider link, cache
  # never refreshed), a loan the cache says is 0, and a depository account. The
  # report said 3 197.46 while its own series ended at 473 197.46 because the
  # house and the loan were read from those stale caches.
  test "the §5 production shape: a property without a current anchor, a loan and cash" do
    property = create_account(name: "Alemannenstraße 14", balance: 0, accountable: Property.new)
    property.entries.create!(
      name: "Valuation", date: Date.current, amount: 350_000, currency: property.currency,
      entryable: Valuation.new(kind: "reconciliation")
    )
    loan = create_account(name: "Baudarlehen", balance: 0, accountable: Loan.new)
    loan.entries.create!(
      name: "Valuation", date: Date.current, amount: 120_000, currency: loan.currency,
      entryable: Valuation.new(kind: "reconciliation")
    )
    create_account(name: "Eingang", balance: 3_197.46, accountable: Depository.new)

    sheet = BalanceSheet.new(@family.reload)

    assert_equal 0, property.reload.balance
    assert_equal 0, loan.reload.balance
    assert_equal 350_000 + 3_197.46, sheet.assets.total.to_d
    assert_equal 120_000, sheet.liabilities.total.to_d
    assert_equal 233_197.46, sheet.net_worth.to_d

    # The whole point of §5: `current` and the account's own history agreed on
    # nothing. With the history written as the report reads it, the two have to
    # match — that is the assertion the production numbers failed.
    period = Period.custom(start_date: Date.current - 3.days, end_date: Date.current)
    { property => 350_000, loan => 120_000,
      @family.accounts.find_by!(name: "Eingang") => 3_197.46 }.each do |account, balance|
      create_balance(account: account, date: period.start_date, balance: balance)
      create_balance(account: account, date: period.end_date, balance: balance)
    end

    series = BalanceSheet.new(@family.reload)
    history_end = series.net_worth_series(period: period).values.last.value.amount

    assert_equal series.net_worth.to_d, history_end.to_d,
      "current net worth must agree with the last point of its own history"
  end

  # A synced liability keeps its bank's figure: its entries are history, and
  # summing them double counts what the bank balance already reflects.
  test "a bank-synced liability is reported at its cached bank balance" do
    card = create_account(name: "PayPal", balance: 19.66, accountable: CreditCard.new)
    item = @family.fio_items.create!(name: "fio", token: "test")
    fio_account = FioAccount.create!(fio_item: item, name: "PayPal", iban: nil, currency: "USD")
    AccountProvider.create!(account: card, provider: fio_account)
    card.entries.create!(entryable: Transaction.new, date: Date.current, amount: -27.02,
                         currency: "USD", name: "Gebühr", source: "fio")

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("19.66"), sheet.liabilities.total.to_d
  end

  # An opening anchor is where a liability's history starts, so the entries after
  # it are exactly what it does not contain: a loan imported at 120 000 with
  # 5 000 of repayments owes 115 000, not 120 000.
  test "a liability is reported at its ledger, not at its opening anchor" do
    loan = create_account(name: "Baudarlehen", balance: 120_000, accountable: Loan.new)
    Account::OpeningBalanceManager.new(loan).set_opening_balance(balance: 120_000, date: 1.year.ago.to_date)
    loan.entries.create!(entryable: Transaction.new, date: 2.months.ago.to_date,
                         amount: -5_000, currency: "USD", name: "Repayment")

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("115000"), sheet.liabilities.total.to_d
  end

  # A reconciliation states what was owed on its own day, not today: returning
  # it alone hid every repayment booked after it (a 120 000 loan reconciled last
  # month still read as 120 000 after 5 000 had been paid back).
  test "a reconciliation is the balance on its date, not after later repayments" do
    loan = create_account(name: "Baudarlehen", balance: 120_000, accountable: Loan.new)
    loan.entries.create!(
      name: "Saldo", date: 1.month.ago.to_date, amount: 120_000, currency: loan.currency,
      entryable: Valuation.new(kind: "reconciliation")
    )
    loan.entries.create!(entryable: Transaction.new, date: 1.week.ago.to_date,
                         amount: -5_000, currency: loan.currency, name: "Repayment")

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("115000"), sheet.liabilities.total.to_d
  end

  # Entry amounts are in their own currency; adding them to a liability's ledger
  # at face value made a EUR repayment reduce a USD balance by 100 dollars.
  test "a liability's ledger converts each entry into the account's currency" do
    ExchangeRate.stubs(:provider).returns(nil)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 1.week.ago.to_date, rate: 1.1)
    loan = create_account(name: "Baudarlehen", balance: 1_000, currency: "USD", accountable: Loan.new)
    loan.entries.create!(entryable: Transaction.new, date: 2.months.ago.to_date,
                         amount: 1_000, currency: "USD", name: "Opening")
    loan.entries.create!(entryable: Transaction.new, date: 1.week.ago.to_date,
                         amount: -100, currency: "EUR", name: "Repayment")

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("890"), sheet.liabilities.total.to_d
  end

  # A synced liability keeps the figure its bank reports. Rebuilding it from an
  # older reconciliation ignored the bank's newest balance (19.66 read as 22.98).
  test "a synced liability reports the bank balance even with an older reconciliation" do
    card = create_account(name: "PayPal", balance: 19.66, accountable: CreditCard.new)
    item = @family.fio_items.create!(name: "fio", token: "test")
    fio_account = FioAccount.create!(fio_item: item, name: "PayPal", iban: nil, currency: "USD")
    AccountProvider.create!(account: card, provider: fio_account)
    card.entries.create!(entryable: Valuation.new(kind: "reconciliation"), name: "Saldo",
                         date: 2.months.ago.to_date, amount: 50, currency: "USD")
    card.entries.create!(entryable: Transaction.new, name: "Gebühr",
                         date: 1.month.ago.to_date, amount: -27.02, currency: "USD")

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("19.66"), sheet.liabilities.total.to_d
  end

  # A scheduled booking is not part of the balance before its date, the same rule
  # the account's own history follows.
  test "a scheduled booking does not change a liability before its date" do
    loan = create_account(name: "Baudarlehen", balance: 120_000, accountable: Loan.new)
    Account::OpeningBalanceManager.new(loan).set_opening_balance(balance: 120_000, date: 1.year.ago.to_date)
    loan.entries.create!(entryable: Transaction.new, name: "Repayment",
                         date: Date.current + 10, amount: -5_000, currency: "USD")

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("120000"), sheet.liabilities.total.to_d
  end

  # A transaction can carry the rate it was converted at; the account's history
  # uses it, so the sheet has to as well (a EUR repayment at 1.2, not 1.1).
  test "a liability's ledger uses a transaction's own exchange rate" do
    ExchangeRate.stubs(:provider).returns(nil)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 1.week.ago.to_date, rate: 1.1)
    loan = create_account(name: "Baudarlehen", balance: 1_000, currency: "USD", accountable: Loan.new)
    loan.entries.create!(entryable: Transaction.new, date: 2.months.ago.to_date,
                         amount: 1_000, currency: "USD", name: "Opening")
    loan.entries.create!(entryable: Transaction.new(extra: { "exchange_rate" => 1.2 }),
                         date: 1.week.ago.to_date, amount: -100, currency: "EUR", name: "Repayment")

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("880"), sheet.liabilities.total.to_d
  end

  # A booking the provider reports as pending is not part of the balance until it
  # posts, the same rule the account's own history follows.
  test "a pending booking does not change a liability" do
    card = create_account(name: "Kreditkarte", balance: 500, accountable: CreditCard.new)
    card.entries.create!(
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } }),
      date: Date.current, amount: 250, currency: card.currency, name: "Pending charge"
    )

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("500"), sheet.liabilities.total.to_d
  end

  # An amortizing loan's installment is not all principal. Summing the raw
  # amounts treated the interest as repaid debt: a 20 000 loan after a 2 000
  # installment at 12 % owes 18 200, not 18 000.
  test "an amortizing loan's balance sheet debt follows its principal, not the installments" do
    create_loan_account(entries: [
      { type: "opening_anchor", date: Date.new(2026, 1, 1), balance: 20_000 },
      { type: "transaction", date: Date.new(2026, 2, 1), amount: -2_000 }
    ])

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("18200"), sheet.liabilities.total.to_d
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

  private
    def create_account(attributes = {})
      account = @family.accounts.create! name: "Test", currency: "USD", **attributes
      account
    end
end
