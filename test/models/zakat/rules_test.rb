require "test_helper"

class Zakat::RulesTest < ActiveSupport::TestCase
  test "every rule has a title, text, status and at least one source" do
    Zakat::Rules.all.each_value do |rule|
      assert rule.title.present?, rule.id
      assert rule.text.present?, rule.id
      assert_includes %w[implemented approximation user_choice planned], rule.status, rule.id
      assert_includes %w[all shafii hanafi], rule.madhab_scope, rule.id
      assert rule.sources.any?, "#{rule.id} has no source"
    end
  end

  test "every rule id referenced in app code exists" do
    ids = Dir[Rails.root.join("app/**/*.{rb,erb}")].flat_map { |f| File.read(f).scan(/"(R\d+)"/).flatten }.uniq

    assert ids.any?
    ids.each { |id| assert Zakat::Rules.exists?(id), "#{id} is used in code but missing from rules.yml" }
  end

  test "madhab policies point at existing rules" do
    [ Zakat::Madhab::Shafii, Zakat::Madhab::Hanafi ].each do |policy|
      assert Zakat::Rules.exists?(policy.hawl_rule_id)
      assert Zakat::Rules.exists?(policy.debt_rule_id)
    end
  end

  test "every rule has an Arabic title and text" do
    Zakat::Rules.all.each_value do |rule|
      assert rule.translations.dig("ar", "title").present?, rule.id
      assert rule.translations.dig("ar", "text").present?, rule.id
      assert_equal rule.translations["ar"]["title"], rule.title_for(:ar)
      assert_equal rule.title, rule.title_for(:en)
    end
  end
end
