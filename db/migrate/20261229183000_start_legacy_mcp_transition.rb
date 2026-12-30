class StartLegacyMcpTransition < ActiveRecord::Migration[8.1]
  def up
    # Never infer MCP ownership from a public application's scope or name.
    # Preserve the first upgrade time even if the migration is retried.
    execute <<~SQL
      INSERT INTO settings (var, value, created_at, updated_at)
      VALUES ('mcp_legacy_scope_transition', '--- true', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
      ON CONFLICT (var) DO NOTHING
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Resetting the transition would extend legacy access."
  end
end
