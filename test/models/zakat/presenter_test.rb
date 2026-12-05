require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::PresenterTest < ActiveSupport::TestCase
  include ZakatTestData

  test "suppresses a result whose account access was revoked after reading" do
    user = users(:family_member)
    date = Date.current - 2
    account = create_zakat_cash(users(:family_admin), closing_on: date)
    share = account.account_shares.find_or_create_by!(user:) { |row| row.permission = "read_only" }
    input = read_zakat(user, date)
    assert_includes input.items.map(&:source_key), account.id
    share.destroy!

    presenter = Zakat::Presenter.new(user:, input:, result: Zakat::Engine.new.call(input))
    assert presenter.changed?
  end
end
