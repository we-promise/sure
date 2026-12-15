class AddAcquiredOnToTrades < ActiveRecord::Migration[8.1]
  def change
    add_column :trades, :acquired_on, :date
  end
end
