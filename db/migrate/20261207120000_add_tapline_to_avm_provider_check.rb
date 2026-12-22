class AddTaplineToAvmProviderCheck < ActiveRecord::Migration[8.1]
  def up
    remove_check_constraint :properties, name: "properties_avm_provider_check"
    add_check_constraint :properties,
      "avm_provider IS NULL OR avm_provider IN ('rentcast', 'realie', 'chimnie', 'terrascoutx', 'tapline')",
      name: "properties_avm_provider_check"
  end

  # The restored constraint would reject any property already set to 'tapline', so rollback stops while one exists.
  def down
    if select_value("SELECT 1 FROM properties WHERE avm_provider = 'tapline' LIMIT 1")
      raise ActiveRecord::MigrationError, "properties still have avm_provider = 'tapline'; set them to NULL before rolling back"
    end
    # Older code reads the earliest valuation as the purchase value, so imported history must go before rollback.
    if select_value("SELECT 1 FROM entries WHERE source = 'avm_history' LIMIT 1")
      raise ActiveRecord::MigrationError, "entries still have source = 'avm_history'; delete them before rolling back"
    end

    remove_check_constraint :properties, name: "properties_avm_provider_check"
    add_check_constraint :properties,
      "avm_provider IS NULL OR avm_provider IN ('rentcast', 'realie', 'chimnie', 'terrascoutx')",
      name: "properties_avm_provider_check"
  end
end
