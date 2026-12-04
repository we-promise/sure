require "test_helper"

class Zakat::HijriTest < ActiveSupport::TestCase
  test "converts to Hijri and back without drift" do
    (Date.new(2020, 1, 1)..Date.new(2027, 12, 31)).step(37).each do |date|
      hijri = Zakat::Hijri.from_date(date)
      assert_equal date, Zakat::Hijri.to_date(hijri.year, hijri.month, hijri.day), "round trip failed for #{date}"
    end
  end

  test "stays within a day of Umm al-Qura month starts" do
    {
      [ 1446, 1, 1 ] => Date.new(2024, 7, 7),
      [ 1446, 9, 1 ] => Date.new(2025, 3, 1),
      [ 1447, 1, 1 ] => Date.new(2025, 6, 26),
      [ 1447, 9, 1 ] => Date.new(2026, 2, 18)
    }.each do |(year, month, day), umm_al_qura|
      tabular = Zakat::Hijri.to_date(year, month, day)
      assert_operator (tabular - umm_al_qura).to_i.abs, :<=, 1, "#{year}-#{month}-#{day}: #{tabular} vs #{umm_al_qura}"
    end
  end

  test "a Hijri year is 354 or 355 days" do
    (Date.new(2015, 1, 1)..Date.new(2030, 1, 1)).step(53).each do |date|
      assert_includes 354..355, (Zakat::Hijri.add_years(date, 1) - date).to_i
    end
  end

  test "labels months in English only, whatever locale is asked for" do
    hijri = Zakat::Hijri.from_date(Zakat::Hijri.to_date(1446, 9, 15))

    assert_equal "15 Ramadan 1446", hijri.label("en")
    assert_equal "15 Ramadan 1446", hijri.label("ar")
  end
end
