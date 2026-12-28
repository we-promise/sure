class AddLocationAddressToEntries < ActiveRecord::Migration[8.1]
  def change
    add_column :entries, :location_address, :jsonb
  end
end
