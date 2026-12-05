require "test_helper"
require_relative "../support/zakat_test_data"

class ZakatLifecycleTest < ActiveSupport::TestCase
  include ZakatTestData

  test "source and profile deletion cascade private confirmations without restricting native deletion" do
    user = users(:empty)
    account = create_zakat_cash(user)
    date = Date.current - 2
    zakat_writer(user, date).save_date(currency: "USD")
    zakat_writer(user, date).save_asset(account.id, confirmed_zakat_cash)
    profile = Zakat::Profile.find_by!(user: user)
    annotation_id = profile.asset_inputs.sole.id
    dated_id = profile.date_inputs.sole.id

    account.destroy!
    assert_not Zakat::AssetInput.exists?(annotation_id)
    assert Zakat::DateInput.exists?(dated_id)
    profile.delete
    assert_not Zakat::DateInput.exists?(dated_id)
    assert User.exists?(user.id)
  end
end
