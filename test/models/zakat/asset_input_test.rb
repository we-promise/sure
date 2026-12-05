require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::AssetInputTest < ActiveSupport::TestCase
  include ZakatTestData

  test "rejects exclusions exceeding the owned share of native cash" do
    user = users(:empty)
    account = create_zakat_cash(user)
    sync_zakat_account(account)
    writer = zakat_writer(user, Date.current - 2)

    assert_raises(ActiveRecord::RecordInvalid) do
      writer.save_asset(account.id, confirmed_zakat_cash.merge(ownership_status: "joint_confirmed", ownership_share: "0.4", entrusted_amount: "4800.0001"))
    end
    assert_raises(ActiveRecord::RecordInvalid) do
      writer.save_asset(account.id, confirmed_zakat_cash.merge(entrusted_amount: "0.00001"))
    end
    assert_not Zakat::Profile.exists?(user: user)
  end
end
