# The shadow rate moves from each family to the instance, per feature (Setting.ai_shadow_rates):
# a shadow run is the operator's experiment, on the operator's model. An instance with one family
# keeps its rate; on any other the operator sets it afresh, and comparisons stop until then. Each
# family's consent to take part (`shadow_categorize`, from 20261216000001) is kept.
class MoveShadowRateToSetting < ActiveRecord::Migration[8.1]
  CONSTRAINT = "chk_families_categorization_shadow_rate".freeze

  def up
    rates = select_values("SELECT categorization_shadow_rate FROM families").map(&:to_f)
    if rates.one? && rates.first.positive? && setting.nil?
      execute "INSERT INTO settings (var, value, created_at, updated_at) " \
              "VALUES ('ai_shadow_rates', #{quote({ "categorize" => rates.first }.to_yaml)}, now(), now())"
      clear_settings_cache
    end

    remove_check_constraint :families, name: CONSTRAINT
    remove_column :families, :categorization_shadow_rate
  end

  def down
    add_column :families, :categorization_shadow_rate, :decimal, precision: 3, scale: 2, default: "0.0", null: false
    add_check_constraint :families, "categorization_shadow_rate >= 0::numeric AND categorization_shadow_rate <= 1::numeric",
                         name: CONSTRAINT

    rate = YAML.safe_load(setting.to_s).to_h["categorize"].to_f
    execute "UPDATE families SET categorization_shadow_rate = #{rate}" if rate.positive? && select_value("SELECT count(*) FROM families").to_i == 1
    # The setting starts with this migration, so no row predates it: the rate is the family's again.
    execute "DELETE FROM settings WHERE var = 'ai_shadow_rates'"
    clear_settings_cache
  end

  private
    def setting = select_value("SELECT value FROM settings WHERE var = 'ai_shadow_rates'")

    def quote(value) = connection.quote(value)

    # rails-settings-cached keeps every setting in one cache entry, which a raw insert doesn't
    # touch. Cleared after commit, so a process reading before then can't cache the old map again.
    def clear_settings_cache
      ActiveRecord.after_all_transactions_commit do
        Setting.clear_cache
      rescue StandardError
        nil
      end
    end
end
