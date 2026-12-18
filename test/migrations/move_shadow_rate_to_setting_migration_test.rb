require "test_helper"
require Rails.root.join("db/migrate/20261216000002_move_shadow_rate_to_setting")

# The shadow rate moves to the instance: one family keeps its rate, several start at none, and the
# families' consents to take part stay as they were.
class MoveShadowRateToSettingMigrationTest < ActiveSupport::TestCase
  setup do
    connection.add_column :families, :categorization_shadow_rate, :decimal, precision: 3, scale: 2, default: "0.0", null: false
    connection.add_check_constraint :families, "categorization_shadow_rate >= 0::numeric AND categorization_shadow_rate <= 1::numeric",
                                    name: MoveShadowRateToSetting::CONSTRAINT
    Family.reset_column_information
    Setting.where(var: "ai_shadow_rates").delete_all
    Setting.clear_cache
  end

  teardown do
    Family.reset_column_information
    Setting.clear_cache
  end

  test "an instance with one family keeps its rate" do
    # The fixtures hold several families, and their users can't be destroyed here: the migration
    # sees the one family's rate.
    MoveShadowRateToSetting.any_instance.stubs(:select_values).with("SELECT categorization_shadow_rate FROM families").returns([ "0.3" ])

    migrate

    assert_equal({ "categorize" => 0.3 }, Setting.stored(:ai_shadow_rates))
    assert_not Family.column_names.include?("categorization_shadow_rate")
  end

  test "an instance with several families starts with no rate, and keeps each family's consent" do
    rate!(families(:dylan_family), 0.3)
    families(:dylan_family).update!(ai_consents: { "shadow_categorize" => { "sends" => [], "at" => Time.current.iso8601, "by" => nil } })

    migrate

    assert_nil Setting.stored(:ai_shadow_rates)
    assert families(:dylan_family).reload.ai_consented?(:shadow_categorize)
  end

  private
    def connection = ActiveRecord::Base.connection

    def rate!(family, rate)
      connection.execute("UPDATE families SET categorization_shadow_rate = #{rate} WHERE id = #{connection.quote(family.id)}")
    end

    def migrate
      ActiveRecord::Migration.suppress_messages { MoveShadowRateToSetting.new.migrate(:up) }
      Family.reset_column_information
    end
end
