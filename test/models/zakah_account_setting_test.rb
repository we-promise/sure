require "test_helper"

class ZakahAccountSettingTest < ActiveSupport::TestCase
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    @depository = accounts(:depository)
  end

  test "accepts an account shared with the user" do
    assert ZakahAccountSetting.new(user: @member, account: @depository).valid?
  end

  test "rejects an account the user can't open" do
    setting = ZakahAccountSetting.new(user: @member, account: accounts(:investment))

    assert_not setting.valid?
    assert setting.errors.of_kind?(:account, :inaccessible)
  end

  test "rejects an asset kind that doesn't fit the account type" do
    property = ZakahAccountSetting.new(user: @admin, account: accounts(:property), asset_kind: "trading")
    assert_not property.valid?
    assert property.errors.of_kind?(:asset_kind, :wrong_account_type)

    assert ZakahAccountSetting.new(user: @admin, account: accounts(:property), asset_kind: "for_resale").valid?

    depository = ZakahAccountSetting.new(user: @admin, account: @depository, asset_kind: "trading")
    assert_not depository.valid?
    assert depository.errors.of_kind?(:asset_kind, :wrong_account_type)
  end

  test "invalid enum values are validation errors" do
    kind = ZakahAccountSetting.new(user: @admin, account: @depository, asset_kind: "bogus")
    assert_not kind.valid?
    assert kind.errors.of_kind?(:asset_kind, :inclusion)
    assert_not kind.errors.of_kind?(:asset_kind, :wrong_account_type)

    offset = ZakahAccountSetting.new(user: @admin, account: @depository, debt_offset: "bogus")
    assert_not offset.valid?
    assert offset.errors.of_kind?(:debt_offset, :inclusion)
  end

  test "one row per user and account" do
    ZakahAccountSetting.create!(user: @admin, account: @depository)

    duplicate = ZakahAccountSetting.new(user: @admin, account: @depository)

    assert_not duplicate.valid?
    assert duplicate.errors.of_kind?(:account_id, :taken)
  end

  test "two users answer the same shared account differently" do
    ZakahAccountSetting.create!(user: @admin, account: @depository, included: true)
    ZakahAccountSetting.create!(user: @member, account: @depository, included: false)

    assert_equal [ @depository.id ], ZakahAccountSetting.accessible_for(@admin).counted.pluck(:account_id)
    assert_empty ZakahAccountSetting.accessible_for(@member).counted
    assert_equal 1, ZakahAccountSetting.accessible_for(@member).count
  end

  test "rows drop out when the share is removed and come back when it's granted again" do
    row = ZakahAccountSetting.create!(user: @member, account: @depository)

    account_shares(:depository_shared_with_member).destroy!

    assert_not_includes ZakahAccountSetting.accessible_for(@member), row
    assert ZakahAccountSetting.exists?(row.id)

    AccountShare.create!(account: accounts(:depository), user: users(:family_member), permission: "read_only")

    assert_includes ZakahAccountSetting.accessible_for(@member), row
  end
end
