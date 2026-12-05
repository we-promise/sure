require "test_helper"

class Zakat::CalculatorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @member = users(:family_member)
    @as_of = Date.current
    Zakat::MetalPrice.create!(metal: "gold", date: @as_of - 800, price_per_gram: 65.7, currency: @family.currency, source: "manual")
  end

  def private_account(owner:, name: "Savings", amount: 10_000, accountable: Depository.new)
    account = Account.create!(family: @family, owner: owner, accountable: accountable, name: name,
                              currency: @family.currency, balance: amount)
    account.account_shares.destroy_all
    account
  end

  def set_balance(account, date, amount)
    account.balances.where(date: date).delete_all
    account.balances.create!(date: date, balance: amount, start_cash_balance: amount, currency: account.currency)
  end

  def only_accounts(*accounts)
    Zakat::AccountScope.any_instance.stubs(:accounts).returns(Account.where(id: accounts.map(&:id)))
  end

  test "T14 another user's private account never enters the result and cannot be classified" do
    mine = private_account(owner: @admin)

    assert_includes Zakat::AccountScope.new(@admin).accounts, mine
    assert_not_includes Zakat::AccountScope.new(@member).accounts, mine
    assert_not Zakat::AccountSetting.new(user: @member, account: mine, category: "cash").valid?
  end

  test "T17 an account hidden from reports still counts toward zakat" do
    hidden = private_account(owner: @admin, name: "Hidden savings")
    hidden.update!(exclude_from_reports: true)

    assert_includes Zakat::AccountScope.new(@admin).accounts, hidden
  end

  test "T23 an account shared in counts zero until the user sets a share" do
    joint = private_account(owner: @admin, name: "Joint")
    AccountShare.create!(account: joint, user: @member, permission: "read_only", include_in_finances: true)

    member_entry = Zakat::AccountScope.new(@member).entries.find { |e| e.account == joint }
    admin_entry = Zakat::AccountScope.new(@admin).entries.find { |e| e.account == joint }
    assert_equal 0, member_entry.ownership_pct
    assert_equal 100, admin_entry.ownership_pct

    @member.zakat_account_settings.create!(account: joint, ownership_pct: 50)
    member_entry = Zakat::AccountScope.new(@member).entries.find { |e| e.account == joint }
    assert_equal 50, member_entry.ownership_pct
  end

  test "a stable balance for over a year is due at 2.5 percent" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 400, 10_000)
    only_accounts(account)

    result = @admin.zakat_result(as_of: @as_of)

    assert_equal :due, result.status
    assert_equal :shafii, result.madhab
    assert_equal BigDecimal("250"), result.zakat_due.amount
    assert_equal BigDecimal("5584.5"), result.nisab.amount.amount
    assert_equal "R8", result.lines.first.rule_id
    assert_equal 12, result.monthly.size
  end

  test "T15 a back-dated dip restarts the Shafi'i year but not the Hanafi one" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 400, 10_000)
    set_balance(account, @as_of - 100, 1_000)
    set_balance(account, @as_of - 99, 10_000)
    only_accounts(account)

    shafii = Zakat::Calculator.new(@admin, as_of: @as_of).compute
    assert_equal :hawl_running, shafii.status
    assert_equal @as_of - 99, shafii.hawl_start

    hanafi = Zakat::Calculator.new(@admin, as_of: @as_of, madhab: "hanafi").compute
    assert_equal :due, hanafi.status
    assert_equal BigDecimal("250"), hanafi.zakat_due.amount
  end

  test "records older than the window estimate the year start instead of reporting missing history" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 900, 10_000)
    only_accounts(account)

    codes = Zakat::Calculator.new(@admin, as_of: @as_of).compute.warnings.map(&:code)
    assert_includes codes, :hawl_start_estimated
    assert_not_includes codes, :missing_history
  end

  test "records that start inside the window report missing history" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 400, 10_000)
    only_accounts(account)

    codes = Zakat::Calculator.new(@admin, as_of: @as_of).compute.warnings.map(&:code)
    assert_includes codes, :missing_history
  end

  test "months before the first recorded balance are marked as having no records" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 100, 10_000)
    only_accounts(account)

    monthly = Zakat::Calculator.new(@admin, as_of: @as_of).compute.monthly
    assert_not monthly.first.balance_history_available
    assert monthly.last.balance_history_available
  end

  test "what if: extra savings today raise the Hanafi amount and the Shafi'i advance" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 200, 10_000)
    only_accounts(account)

    hanafi = Zakat::Calculator.new(@admin, as_of: @as_of, madhab: "hanafi", overrides: { extra_amount: "10000" }).result
    assert_equal BigDecimal("500"), hanafi.zakat_due.amount

    shafii = Zakat::Calculator.new(@admin, as_of: @as_of, overrides: { "extra_amount" => 10_000 }).result
    assert_equal BigDecimal("250"), shafii.zakat_due.amount
    assert_equal BigDecimal("250"), shafii.zakat_advance.amount
    assert_includes shafii.lines.map(&:account_name), I18n.t("zakat.what_if.extra_amount")
  end

  test "what if: results are cached apart from the saved result" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 200, 10_000)
    only_accounts(account)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    saved = Zakat::Calculator.new(@admin, as_of: @as_of, madhab: "hanafi").result
    what_if = Zakat::Calculator.new(@admin, as_of: @as_of, madhab: "hanafi", overrides: { extra_amount: "10000" }).result
    again = Zakat::Calculator.new(@admin, as_of: @as_of, madhab: "hanafi").result

    assert_equal BigDecimal("250"), saved.zakat_due.amount
    assert_equal BigDecimal("500"), what_if.zakat_due.amount
    assert_equal saved.zakat_due, again.zakat_due
  end

  test "what if: a gregorian year uses the solar rate without saving it" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 400, 10_000)
    only_accounts(account)

    result = Zakat::Calculator.new(@admin, as_of: @as_of, overrides: { calendar: "gregorian" }).result

    assert_equal BigDecimal("0.02577"), result.rate
    assert_nil @admin.reload.zakat_profile
  end

  test "what if ignores unknown keys, unknown values and negative amounts" do
    clean = Zakat::Calculator.clean_overrides(madhab: "hanafi", calendar: "lunar-ish", nisab_standard: "silver",
                                              extra_amount: "-5", user_id: "x")

    assert_equal({ "nisab_standard" => "silver" }, clean)
  end

  test "recorded payments reduce what remains" do
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 400, 10_000)
    only_accounts(account)
    @admin.zakat_payments.create!(amount: 250, currency: @family.currency, paid_on: @as_of - 10)

    result = Zakat::Calculator.new(@admin, as_of: @as_of).compute
    assert_equal :paid, result.status
    assert_equal 0, result.remaining.amount
  end

  test "no gold price asks for one instead of guessing" do
    Zakat::MetalPrice.delete_all
    account = private_account(owner: @admin)
    set_balance(account, @as_of - 400, 10_000)
    only_accounts(account)

    result = Zakat::Calculator.new(@admin, as_of: @as_of).compute
    assert_equal :needs_price, result.status
    assert_equal :low, result.confidence
  end

  test "T18 an unclassified other asset lowers confidence" do
    asset = private_account(owner: @admin, name: "Painting", accountable: OtherAsset.new)
    set_balance(asset, @as_of - 400, 4_000)
    only_accounts(asset)

    result = Zakat::Calculator.new(@admin, as_of: @as_of).compute
    assert_includes result.warnings.map(&:code), :unclassified_asset
    assert_equal :low, result.confidence
  end
end
