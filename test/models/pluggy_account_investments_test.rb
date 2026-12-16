require "test_helper"

class PluggyAccountInvestmentsTest < ActiveSupport::TestCase
  test "investment columns exist" do
    cols = PluggyAccount.column_names
    %w[raw_holdings_payload last_holdings_sync].each do |c|
      assert_includes cols, c, "missing column #{c}"
    end
  end

  test "holdings snapshot stores payload" do
    acct = pluggy_accounts(:one)
    acct.upsert_pluggy_holdings_snapshot!([ { "code" => "PETR4", "quantity" => 100 } ])
    assert_equal [ { "code" => "PETR4", "quantity" => 100 } ], acct.reload.raw_holdings_payload
  end
end
