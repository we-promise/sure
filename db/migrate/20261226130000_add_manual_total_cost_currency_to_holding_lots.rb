class AddManualTotalCostCurrencyToHoldingLots < ActiveRecord::Migration[8.1]
  def up
    add_column :holding_lots, :manual_total_cost_currency, :string

    # The lot's own currency is the account's as of the last materialization,
    # so a change not yet synced still leaves the one the cost was saved in.
    execute <<~SQL.squish
      UPDATE holding_lots SET manual_total_cost_currency = currency WHERE manual_total_cost IS NOT NULL
    SQL
  end

  def down
    remove_column :holding_lots, :manual_total_cost_currency
  end
end
