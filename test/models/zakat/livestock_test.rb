require "test_helper"

class Zakat::LivestockTest < ActiveSupport::TestCase
  test "sheep schedule" do
    { 39 => 0, 40 => 1, 120 => 1, 121 => 2, 200 => 2, 201 => 3, 399 => 3, 400 => 4, 550 => 5 }.each do |count, due|
      assert_equal due, Zakat::Livestock.sheep_due(count), "#{count} sheep"
    end
  end

  test "cattle schedule covers the herd with tabi' and musinna" do
    assert_equal({}, Zakat::Livestock.cattle_due(29))
    assert_equal({ tabi: 1 }, Zakat::Livestock.cattle_due(30))
    assert_equal({ musinna: 1 }, Zakat::Livestock.cattle_due(40))
    assert_equal({ tabi: 2 }, Zakat::Livestock.cattle_due(60))
    assert_equal({ tabi: 1, musinna: 1 }, Zakat::Livestock.cattle_due(70))

    due = Zakat::Livestock.cattle_due(120)
    assert_equal 120, due.fetch(:tabi, 0) * 30 + due.fetch(:musinna, 0) * 40
  end

  test "camel schedule" do
    {
      4 => {}, 5 => { sheep: 1 }, 24 => { sheep: 4 }, 25 => { bint_makhad: 1 }, 36 => { bint_labun: 1 },
      46 => { hiqqa: 1 }, 61 => { jadhaa: 1 }, 76 => { bint_labun: 2 }, 91 => { hiqqa: 2 },
      121 => { bint_labun: 3 }, 130 => { hiqqa: 1, bint_labun: 2 }
    }.each do |count, due|
      assert_equal due, Zakat::Livestock.camel_due(count), "#{count} camels"
    end
  end

  test "a grazing flock past its hawl owes sheep" do
    herd = ZakatLivestockHerd.new(species: "sheep_goat", head_count: 150, purpose: "grazing", held_since: 2.years.ago.to_date, ownership_percent: 100)

    assessment = Zakat::Livestock.new(profile: Zakat::Profile.new(madhab: "hanafi")).assess(herd)

    assert_equal "due", assessment.reason
    assert_equal({ sheep: 2 }, assessment.due)
    assert assessment.hawl_complete
  end

  test "fed animals are exempt where grazing is required, but not for Malikis" do
    herd = ZakatLivestockHerd.new(species: "sheep_goat", head_count: 50, purpose: "fed", held_since: 2.years.ago.to_date, ownership_percent: 100)

    assert_equal "not_grazing", Zakat::Livestock.new(profile: Zakat::Profile.new(madhab: "shafii")).assess(herd).reason
    assert_equal "due", Zakat::Livestock.new(profile: Zakat::Profile.new(madhab: "maliki")).assess(herd).reason
  end

  test "animals kept for sale are trade goods at 2.5% of value" do
    herd = ZakatLivestockHerd.new(species: "cattle", head_count: 10, purpose: "trade", held_since: 2.years.ago.to_date,
                                  ownership_percent: 100, price_per_head: 1000, currency: "USD")

    assessment = Zakat::Livestock.new(profile: Zakat::Profile.new(madhab: "contemporary")).assess(herd)

    assert_equal "trade_goods", assessment.reason
    assert_equal BigDecimal("250"), assessment.cash_value
  end

  test "a herd still in its first hawl owes nothing yet" do
    herd = ZakatLivestockHerd.new(species: "sheep_goat", head_count: 60, purpose: "grazing", held_since: 2.months.ago.to_date, ownership_percent: 100)

    assessment = Zakat::Livestock.new(profile: Zakat::Profile.new(madhab: "hanbali")).assess(herd)

    assert_equal "hawl_in_progress", assessment.reason
  end
end
