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
    assert_equal depository_group.total, depository_group.subgroups("institution", user: member).sum(&:total)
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
    card = create_account(name: "Card", balance: 0, accountable: CreditCard.new, owner: user)
    user.update_manual_account_order("depository", [ savings.id, checking.id ])
    user.update_manual_account_order("credit_card", [ card.id ])

    create_account(name: "Brokerage", balance: 0, accountable: Depository.new, owner: user)
    create_account(name: "Another", balance: 0, accountable: Depository.new, owner: user)

    balance_sheet = BalanceSheet.new(@family, user: user)

    assert_equal %w[Savings Checking Another Brokerage], balance_sheet.assets.account_groups.first.accounts.map(&:name)
    assert_equal %w[Card], balance_sheet.liabilities.account_groups.first.accounts.map(&:name)
  end

  test "orders groups, other groupings' accounts and subgroups by the lists saved per dimension" do
    user = users(:empty)
    user.update!(default_account_order: "manual")
    ing = create_account(name: "B ING", balance: 0, accountable: Depository.new, owner: user, institution_name: "ING", currency: "USD")
    bank = create_account(name: "A Bank", balance: 0, accountable: Investment.new, owner: user, institution_name: "ING", currency: "EUR")
    spk = create_account(name: "C Sparkasse", balance: 0, accountable: Depository.new, owner: user, institution_name: "Sparkasse", currency: "USD")

    sparkasse_key = "asset_#{AccountGrouping.group_key("institution", "sparkasse")}"
    user.update_manual_list_order("groups", "institution", [ sparkasse_key ])
    user.update_manual_list_order("groups", "account_type", %w[investment depository])
    user.update_manual_list_order("accounts", "institution", [ ing.id, bank.id ])
    ing_key = "asset_#{AccountGrouping.group_key("institution", "ing")}"
    usd_token = Digest::SHA256.hexdigest("USD").first(12)
    user.update_manual_list_order("subgroups", "currency", [ usd_token ], scope: ing_key)

    assets = BalanceSheet.new(@family, user: user).assets

    by_institution = assets.account_groups(by: "institution", user: user)
    assert_equal %w[Sparkasse ING], by_institution.map(&:name), "saved groups first, the rest after them"
    assert_equal [ ing.id, bank.id ], by_institution.last.accounts.map(&:id), "the institution order, not the type order"
    assert_equal [ spk.id ], by_institution.first.accounts.map(&:id)

    assert_equal %w[investment depository], assets.account_groups(by: "account_type", user: user).map(&:key)
    assert_equal %w[USD EUR], by_institution.last.subgroups("currency", user: user).map(&:name)

    user.update!(default_account_order: "name_asc")
    assets = BalanceSheet.new(@family, user: user).assets
    assert_equal %w[ING Sparkasse], assets.account_groups(by: "institution", user: user).map(&:name), "only with the manual order"
    assert_equal %w[depository investment], assets.account_groups(by: "account_type", user: user).map(&:key)
  end

  test "splits an account group into subgroups whose totals add up" do
    create_account(balance: 1000, accountable: Depository.new, institution_name: "ING")
    create_account(balance: 2000, accountable: Depository.new, institution_name: " ing ")
    create_account(balance: 4000, accountable: Depository.new, institution_name: "Sparkasse")
    create_account(balance: 8000, accountable: Depository.new)
    create_account(balance: 15000, accountable: OtherAsset.new)

    group = BalanceSheet.new(@family).assets.account_groups.find { |ag| ag.key == "depository" }
    subgroups = group.subgroups("institution", user: users(:empty))

    assert_equal [ "ING", "Sparkasse", I18n.t("account_grouping.none") ], subgroups.map(&:name)
    assert_equal [ 3000, 4000, 8000 ], subgroups.map(&:total)
    assert_equal group.total, subgroups.sum(&:total)
    assert_in_delta group.weight, subgroups.sum(&:weight), 0.001
  end

  test "offsetting subgroups keep their share of the classification" do
    create_account(balance: 1000, accountable: Depository.new, custom_group: "A")
    create_account(balance: -1000, accountable: Depository.new, custom_group: "B")
    create_account(balance: 10000, accountable: OtherAsset.new)

    group = BalanceSheet.new(@family).assets.account_groups.find { |ag| ag.key == "depository" }
    subgroups = group.subgroups("custom_group", user: users(:empty))

    assert_equal [ 10, -10 ], subgroups.map { |subgroup| subgroup.weight.round }
  end

  test "a group whose accounts share one value still shows its one subgroup" do
    create_account(balance: 1000, accountable: Depository.new, custom_group: "Kids")
    create_account(balance: 2000, accountable: Depository.new, custom_group: "kids")
    create_account(balance: 500, accountable: CreditCard.new)

    balance_sheet = BalanceSheet.new(@family)
    group = balance_sheet.assets.account_groups.first
    credit_cards = balance_sheet.liabilities.account_groups.first

    assert_equal [ "Kids" ], group.subgroups("custom_group", user: users(:empty)).map(&:name)
    assert_equal [ I18n.t("account_grouping.none") ], credit_cards.subgroups("custom_group", user: users(:empty)).map(&:name)
    assert_equal [ 500 ], credit_cards.subgroups("custom_group", user: users(:empty)).map(&:total)
    assert_empty group.subgroups("unknown", user: users(:empty))
  end

  test "a type group skips a second level its account type does not have" do
    create_account(balance: 1000, accountable: Depository.new, subtype: "checking")
    create_account(balance: 2000, accountable: Depository.new)
    create_account(balance: 5000, accountable: Vehicle.new)
    create_account(balance: 500, accountable: CreditCard.new)

    balance_sheet = BalanceSheet.new(@family)
    depositories = balance_sheet.assets.account_groups.find { |ag| ag.key == "depository" }
    vehicles = balance_sheet.assets.account_groups.find { |ag| ag.key == "vehicle" }
    credit_cards = balance_sheet.liabilities.account_groups.first

    assert_equal [ Depository.long_subtype_label_for("checking"), I18n.t("account_grouping.none") ],
                 depositories.subgroups("subtype", user: users(:empty)).map(&:name)
    assert_empty vehicles.subgroups("subtype", user: users(:empty))
    assert_empty credit_cards.subgroups("subtype", user: users(:empty))
    assert_empty depositories.subgroups("tax_treatment", user: users(:empty))
  end

  test "a first-level type fallback behaves like a type group" do
    create_account(balance: 1000, accountable: Investment.new, subtype: "brokerage")
    create_account(balance: 5000, accountable: Vehicle.new)

    groups = BalanceSheet.new(@family).assets.account_groups(by: "tax_treatment", user: users(:empty))
    vehicles = groups.find { |group| group.name == Vehicle.display_name }

    assert vehicles.type_group?
    assert_equal "vehicle", vehicles.key
    assert_equal Vehicle.color, vehicles.color
    assert_empty vehicles.subgroups("subtype", user: users(:empty))
    assert_equal 5000, vehicles.total
  end

  test "a type fallback group skips account type as second level" do
    create_account(balance: 1000, accountable: Investment.new, subtype: "brokerage")
    create_account(balance: 5000, accountable: Vehicle.new)

    groups = BalanceSheet.new(@family).assets.account_groups(by: "tax_treatment", user: users(:empty))
    vehicles = groups.find { |group| group.name == Vehicle.display_name }
    other = groups.find { |group| !group.type_group? }

    assert_empty vehicles.subgroups("account_type", user: users(:empty))
    assert_equal [ Investment.display_name ], other.subgroups("account_type", user: users(:empty)).map(&:name)
  end

  test "groups accounts by another first level across account types" do
    create_account(balance: 1000, accountable: Depository.new, institution_name: "ING")
    create_account(balance: 2000, accountable: Investment.new, institution_name: "ing")
    create_account(balance: 4000, accountable: Depository.new, institution_name: "Sparkasse")
    create_account(balance: 8000, accountable: OtherAsset.new)
    create_account(balance: 500, accountable: CreditCard.new, institution_name: "ING")

    balance_sheet = BalanceSheet.new(@family)
    groups = balance_sheet.assets.account_groups(by: "institution", user: users(:empty))

    assert_equal [ "ING", "Sparkasse", I18n.t("account_grouping.none") ], groups.map(&:name)
    assert_equal [ 3000, 4000, 8000 ], groups.map(&:total)
    assert_equal balance_sheet.assets.total, groups.sum(&:total)
    assert_in_delta 100, groups.sum(&:weight), 0.001
    assert groups.none?(&:type_group?)
    assert groups.all? { |group| group.color.present? }

    liability_groups = balance_sheet.liabilities.account_groups(by: "institution", user: users(:empty))
    assert_equal [ "ING" ], liability_groups.map(&:name)
    assert_equal 500, liability_groups.first.total

    all_keys = balance_sheet.account_groups(by: "institution", user: users(:empty)).map(&:key)
    assert_equal all_keys.uniq, all_keys, "an asset and a debt group with the same value need distinct keys"
  end

  test "splits a first level by account type as second level" do
    create_account(balance: 1000, accountable: Depository.new, custom_group: "Household")
    create_account(balance: 2000, accountable: Investment.new, custom_group: "Household")

    group = BalanceSheet.new(@family).assets.account_groups(by: "custom_group", user: users(:empty)).first
    subgroups = group.subgroups("account_type", user: users(:empty))

    assert_equal "Household", group.name
    assert_equal [ Depository.display_name, Investment.display_name ], subgroups.map(&:name)
    assert_equal [ 1000, 2000 ], subgroups.map(&:total)
  end

  test "groups by ownership for the balance sheet's own viewer by default" do
    viewer = users(:empty)
    create_account(balance: 1000, accountable: Depository.new, owner: viewer)

    groups = BalanceSheet.new(@family, user: viewer).account_groups(by: "ownership")

    assert_equal [ I18n.t("account_grouping.ownership.mine") ], groups.map(&:name)
  end

  test "account type as first level keeps the default type groups" do
    create_account(balance: 1000, accountable: Depository.new)

    default_keys = BalanceSheet.new(@family).assets.account_groups.map(&:key)
    by_type_keys = BalanceSheet.new(@family).assets.account_groups(by: "account_type", user: users(:empty)).map(&:key)

    assert_equal default_keys, by_type_keys
    assert BalanceSheet.new(@family).assets.account_groups.all?(&:type_group?)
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
