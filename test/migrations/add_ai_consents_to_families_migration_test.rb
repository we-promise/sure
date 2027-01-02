require "test_helper"
require Rails.root.join("db/migrate/20261216000001_add_ai_consents_to_families")

# The upgrade keeps what ran before families recorded consent, and starts nothing new: background
# features ran while an active admin had AI on, a member's features while any member had it on.
class AddAiConsentsToFamiliesMigrationTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @member = users(:family_member)
    connection.remove_check_constraint :families, name: "chk_families_assistant_type"
    connection.remove_column :families, :ai_consents
    # As it was before 20261216000002 moved the shadow rate to the instance.
    connection.add_column :families, :categorization_shadow_rate, :decimal, precision: 3, scale: 2, default: "0.0", null: false
    Family.reset_column_information
  end

  teardown do
    Family.reset_column_information
  end

  test "a family whose admin had AI on keeps every feature it ran" do
    migrate

    assert_equal Ai::Routes::CONSENT_ROWS.map(&:to_s).sort, consents(@family).keys.sort
    assert_nil consents(@family).dig("categorize", "by")
    assert_equal AddAiConsentsToFamilies::SENDS["categorize"], consents(@family).dig("categorize", "sends")
  end

  test "an mcp_only family gets chat off, with bills and its background features on, and becomes builtin" do
    set_assistant_type("mcp_only")

    migrate

    assert_not consents(@family).key?("chat")
    assert consents(@family).key?("bill_setup")
    assert consents(@family).key?("categorize")
    assert_equal "builtin", Family.find(@family.id).assistant_type
  end

  test "ASSISTANT_TYPE, which overrode each family's own type, is kept as theirs" do
    { "mcp_only" => "builtin", "builtin" => "external", "external" => "mcp_only" }.each do |env, saved|
      set_assistant_type(saved)
      ClimateControl.modify(ASSISTANT_TYPE: env) { migrate }

      assert_equal env != "mcp_only", consents(@family).key?("chat"), env
      assert_equal env == "external" ? "external" : "builtin", Family.find(@family.id).assistant_type, env
      roll_back
    end
  end

  test "without a known ASSISTANT_TYPE each family's own type counts" do
    [ nil, "", "other" ].each do |env|
      set_assistant_type("external")
      ClimateControl.modify(ASSISTANT_TYPE: env) { migrate }

      assert consents(@family).key?("chat")
      assert_equal "external", Family.find(@family.id).assistant_type
      roll_back
    end
  end

  test "a family where only a member had AI on gets only the features a member starts" do
    @admin.update_column(:ai_enabled, false)

    migrate

    assert_equal %w[bill_setup chat embed extract_pdf], consents(@family).keys.sort
  end

  test "an inactive admin's switch isn't the family's consent" do
    @admin.update_columns(ai_enabled: true, active: false)
    @member.update_column(:ai_enabled, false)
    @family.users.where.not(id: [ @admin.id, @member.id ]).update_all(ai_enabled: false)

    migrate

    assert_not consents(@family).key?("categorize")
  end

  test "a family with a shadow rate keeps its shadow runs" do
    connection.execute("UPDATE families SET categorization_shadow_rate = 0.1 WHERE id = #{connection.quote(@family.id)}")

    migrate

    assert consents(@family).key?("shadow_categorize")
  end

  test "a family where no one had AI on starts with every row off" do
    @family.users.update_all(ai_enabled: false)

    migrate

    assert_equal({}, consents(@family))
  end

  private
    def connection = ActiveRecord::Base.connection

    def migrate
      ActiveRecord::Migration.suppress_messages { AddAiConsentsToFamilies.new.migrate(:up) }
      Family.reset_column_information
    end

    def roll_back
      ActiveRecord::Migration.suppress_messages { AddAiConsentsToFamilies.new.migrate(:down) }
      Family.reset_column_information
    end

    def set_assistant_type(type)
      connection.execute("UPDATE families SET assistant_type = #{connection.quote(type)} WHERE id = #{connection.quote(@family.id)}")
    end

    def consents(family) = Family.find(family.id).ai_consents
end
