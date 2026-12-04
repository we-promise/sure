require "test_helper"

class Zakat::RulebookTest < ActiveSupport::TestCase
  setup do
    @rulebook = Zakat::Rulebook.instance
  end

  # The Arabic wording is kept as reference data for the API catalog; the
  # pages only ever display English (see the next test).
  test "every rule has an English and Arabic title and ruling, and cites a source" do
    @rulebook.rules.each do |rule|
      %w[en ar].each do |locale|
        assert rule.titles[locale].present?, "#{rule.id} has no #{locale} title"
        assert rule.rulings[locale].present?, "#{rule.id} has no #{locale} ruling"
      end
      assert rule.sources.any?, "#{rule.id} cites no source"
      rule.sources.each { |source| assert_match %r{\Ahttps?://}, source.url, "#{rule.id} source #{source.key} has no URL" }
    end
  end

  test "displayed rule, topic and madhab text is English whatever the app locale" do
    rule = @rulebook.rules.first
    I18n.with_locale(:de) do
      assert_equal rule.titles["en"], rule.title
      assert_equal rule.rulings["en"], rule.ruling
      assert_equal "Hanafi", @rulebook.madhab_label("hanafi")
      assert_equal "Hanafi", Zakat::Profile.new(madhab: "hanafi").label
    end
  end

  test "every madhab profile answers every topic with a known option" do
    @rulebook.madhabs.each do |madhab|
      settings = @rulebook.profile_definition(madhab).fetch("settings")
      assert_equal @rulebook.topic_keys.sort, settings.keys.sort, "#{madhab} must answer every topic"
      settings.each do |topic, option|
        assert_includes @rulebook.options_for(topic), option, "#{madhab}: unknown option #{option} for #{topic}"
      end
    end
  end

  test "the five profiles cover the four schools and a contemporary profile" do
    assert_equal %w[contemporary hanafi hanbali maliki shafii], @rulebook.madhabs.sort
    assert_equal Zakat::Profile::MADHABS.sort, @rulebook.madhabs.sort
  end

  test "contested topics are those the schools answer differently" do
    contested = @rulebook.contested_topics

    assert_includes contested, "nisab_basis"
    assert_includes contested, "hawl_method"
    assert_includes contested, "jewelry"
    assert_not_includes contested, "crops_rate"
  end

  test "rule ids are unique and looked up both ways" do
    rule = @rulebook.rule_for(:hawl_method, :start_end)

    assert_equal "HAWL-HNF", rule.id
    assert_equal rule, @rulebook.rule("HAWL-HNF")
    assert_raises(Zakat::Rulebook::Error) { @rulebook.rule("NOPE") }
  end

  test "rule text falls back to English for other locales" do
    rule = @rulebook.rule("HAWL-HNF")

    assert_equal rule.title("en"), rule.title("de")
  end

  test "catalog json lists topics, profiles and contested topics" do
    json = @rulebook.catalog_json

    assert_equal @rulebook.topic_keys.size, json[:topics].size
    assert_equal 5, json[:profiles].size
    assert_equal @rulebook.contested_topics, json[:contested_topics]
  end
end
