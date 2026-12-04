require "test_helper"

class ZakatAccountSettingTest < ActiveSupport::TestCase
  test "a new setting is auto with no percentage" do
    setting = ZakatAccountSetting.new(account: accounts(:depository))

    assert setting.valid?
    assert_equal "auto", setting.treatment
    assert_nil setting.zakatable_percent
  end

  test "the percentage must be between 0 and 100" do
    setting = ZakatAccountSetting.new(account: accounts(:investment), treatment: "investment_partial")

    [ BigDecimal("0"), BigDecimal("30.5"), BigDecimal("100") ].each do |percent|
      setting.zakatable_percent = percent
      assert setting.valid?, "#{percent} should be accepted"
    end

    [ BigDecimal("-1"), BigDecimal("100.01") ].each do |percent|
      setting.zakatable_percent = percent
      assert_not setting.valid?, "#{percent} should be refused"
    end
  end

  test "unknown treatments are refused" do
    assert_not ZakatAccountSetting.new(account: accounts(:depository), treatment: "lottery").valid?
  end

  test "an asset cannot be treated as a debt, nor a debt as an asset" do
    assert_not ZakatAccountSetting.new(account: accounts(:depository), treatment: "debt_short_term").valid?
    assert_not ZakatAccountSetting.new(account: accounts(:credit_card), treatment: "cash").valid?

    assert ZakatAccountSetting.new(account: accounts(:credit_card), treatment: "exempt").valid?
    assert ZakatAccountSetting.new(account: accounts(:loan), treatment: "debt_short_term").valid?
  end

  test "an account has at most one setting" do
    duplicate = ZakatAccountSetting.new(account: accounts(:other_asset), treatment: "cash")

    assert_not duplicate.valid?
    assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
  end

  test "the database refuses an out-of-range percentage" do
    setting = zakat_account_settings(:gold_coins)

    assert_raises(ActiveRecord::StatementInvalid) { setting.update_column(:zakatable_percent, 150) }
  end

  test "the setting is removed with its account" do
    account = accounts(:other_asset)

    assert_equal zakat_account_settings(:gold_coins), account.zakat_account_setting
    assert_equal :destroy, Account.reflect_on_association(:zakat_account_setting).options[:dependent]
  end
end
