require "test_helper"

class Zakat::CropsTest < ActiveSupport::TestCase
  def harvest(crop:, kg:, irrigation: "rain", **attrs)
    ZakatHarvest.new(crop: crop, quantity_kg: kg, irrigation: irrigation, harvested_on: Date.new(2025, 10, 1), ownership_percent: 100, **attrs)
  end

  test "rain-fed wheat above the nisab owes a tenth, irrigated a twentieth" do
    crops = Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "contemporary"))

    assert_equal BigDecimal("100"), crops.assess(harvest(crop: "wheat", kg: 1000)).due_kg
    assert_equal BigDecimal("50"), crops.assess(harvest(crop: "wheat", kg: 1000, irrigation: "irrigated")).due_kg
    assert_equal BigDecimal("75"), crops.assess(harvest(crop: "wheat", kg: 1000, irrigation: "mixed")).due_kg
  end

  test "below five awsuq nothing is due, except for Hanafis who set no nisab" do
    small = harvest(crop: "barley", kg: 500)

    assert_equal "below_nisab", Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "shafii")).assess(small).reason
    assert_equal "due", Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "hanafi")).assess(small).reason
  end

  test "olives are zakatable for Hanafis and Malikis, not for Shafi'is and Hanbalis" do
    olives = harvest(crop: "olives", kg: 2000, output_kg: 400)

    assert Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "hanafi")).assess(olives).zakatable
    assert Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "maliki")).assess(olives).zakatable
    assert_equal "not_zakatable_in_madhab", Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "shafii")).assess(olives).reason
    assert_equal "not_zakatable_in_madhab", Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "hanbali")).assess(olives).reason
  end

  test "olive zakat can be paid from the oil" do
    olives = harvest(crop: "olives", kg: 2000, output_kg: 400)

    assessment = Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "maliki")).assess(olives)

    assert_equal BigDecimal("200"), assessment.due_kg
    assert_equal BigDecimal("40"), assessment.due_oil_kg
  end

  test "harvests of one crop in one Hijri year are combined for the nisab" do
    crops = Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "contemporary"))
    first = harvest(crop: "dates", kg: 400)
    second = harvest(crop: "dates", kg: 400, harvested_on: Date.new(2025, 10, 20))

    assessments = crops.assess_all([ first, second ])

    assert assessments.all?(&:zakatable)
    assert assessments.all? { |a| a.season_kg == BigDecimal("800") }
  end

  test "Shafi'is limit crops to stored staples" do
    crops = Zakat::Crops.new(profile: Zakat::Profile.new(madhab: "shafii"))

    assert crops.zakatable_crop?("wheat")
    assert_not crops.zakatable_crop?("vegetables")
    assert_not crops.zakatable_crop?("almonds")
  end
end
