require "test_helper"

class Security::ManualClassificationTest < ActiveSupport::TestCase
  test "the unchanged fields are read after the security is locked" do
    security = securities(:aapl)
    security.update_columns(asset_class: "equity", asset_sub_class: "stock", sector: "Technology", region: "europe")
    shown = { asset_class: "equity", asset_sub_class: "stock", sector: "Technology", region: "europe" }
    loaded = Security.find(security.id)
    security.update_columns(region: "asia_pacific")

    assert Security::ManualClassification.new(loaded, submitted: shown.merge(sector: "Energy"), previous: shown).save

    assert_equal({ "sector" => "Energy", "region" => "asia_pacific" }, security.reload.slice(:sector, :region))
  end

  test "an error names the field as the drawer does" do
    blank = Security::ManualClassification::FIELDS.index_with { "" }
    answer = Security::ManualClassification.new(securities(:aapl), submitted: blank, previous: blank.merge(asset_class: "equity"))

    I18n.with_locale(:de) do
      assert_not answer.save
      assert_match(/\A#{I18n.t("securities.classification.asset_class_label")} /, answer.errors.full_messages.sole)
    end
  end
end
