require "test_helper"

class SettleMaturedBondPositionsJobTest < ActiveJob::TestCase
  include BondPositionsTestHelper

  setup do
    @account = accounts(:investment)
  end

  test "settles bonds that have matured and syncs their accounts" do
    matured, open = travel_to(Date.new(2026, 1, 1)) do
      [
        create_bond_position(account: @account, purchased_on: Date.new(2026, 1, 1), term_months: 6),
        create_bond_position(account: @account, purchased_on: Date.new(2026, 1, 1), term_months: 24)
      ]
    end

    assert_enqueued_with(job: SyncJob) do
      SettleMaturedBondPositionsJob.perform_now(on: Date.new(2026, 7, 1))
    end

    assert_equal Date.new(2026, 7, 1), matured.reload.closed_on
    assert matured.settlement_entry.present?
    assert_not open.reload.settled?
  end

  test "a bond that fails to settle stays open and doesn't stop the others" do
    failing, other = travel_to(Date.new(2026, 1, 1)) do
      [
        create_bond_position(account: @account, purchased_on: Date.new(2026, 1, 1), term_months: 6, amount: 1000),
        create_bond_position(account: @account, purchased_on: Date.new(2026, 1, 2), term_months: 6, amount: 2000)
      ]
    end
    original = BondPosition.instance_method(:settle_if_matured!)
    failing_id = failing.id
    BondPosition.define_method(:settle_if_matured!) do |**kwargs|
      raise "boom" if id == failing_id

      original.bind_call(self, **kwargs)
    end

    assert_difference "DebugLogEntry.count", 1 do
      SettleMaturedBondPositionsJob.perform_now(on: Date.new(2026, 7, 5))
    end

    assert_not failing.reload.settled?
    assert other.reload.settled?
  ensure
    BondPosition.define_method(:settle_if_matured!, original) if original
  end
end
