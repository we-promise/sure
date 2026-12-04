# Per-user madhab defaults for the zakat feature, kept entirely inside the
# zakat tables (users rows are never touched).
#
# - madhab_source records how a profile's madhab was set:
#     explicit              the user picked it (setup or settings)
#     existing_user_default the user existed when this migration ran and had not
#                           chosen; they get Contemporary
#     skipped_default       a new user skipped setup; Contemporary as fallback
# - Every user that exists when this migration runs is an "existing user"; the
#   migration's own run is the launch boundary, so there is no guessed date.
#   ON CONFLICT DO NOTHING keeps any profile that already exists (an explicit
#   choice is never overwritten) and makes re-running the backfill harmless.
class AddZakatProfileDefaults < ActiveRecord::Migration[8.1]
  SOURCES = %w[explicit existing_user_default skipped_default].freeze

  def up
    add_column :zakat_profiles, :madhab_source, :string, null: false, default: "explicit"
    add_check_constraint :zakat_profiles,
                         "madhab_source IN (#{SOURCES.map { |s| "'#{s}'" }.join(',')})",
                         name: "chk_zakat_profiles_madhab_source"

    execute <<~SQL
      INSERT INTO zakat_profiles (user_id, madhab, madhab_source, overrides, param_overrides, created_at, updated_at)
      SELECT users.id, 'contemporary', 'existing_user_default', '{}'::jsonb, '{}'::jsonb, NOW(), NOW()
      FROM users
      ON CONFLICT (user_id) DO NOTHING
    SQL
  end

  def down
    remove_check_constraint :zakat_profiles, name: "chk_zakat_profiles_madhab_source"
    remove_column :zakat_profiles, :madhab_source
  end
end
