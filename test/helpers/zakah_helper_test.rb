require "test_helper"

class ZakahHelperTest < ActionView::TestCase
  include ZakahHelper

  test "a gap names its account and date" do
    gap = Zakah::Gap.new(reason: :missing_fx_rate, subject: accounts(:depository), on: Date.new(2026, 1, 5))

    assert_equal "Checking Account: no exchange rate for January 05, 2026.", zakah_gap_message(gap)
  end

  test "a gap about an amount reads without an account" do
    gap = Zakah::Gap.new(reason: :missing_amount, subject: :eligible_debt)

    assert_equal I18n.t("zakah.gaps.missing_amount"), zakah_gap_message(gap)
  end

  test "missing metal quotes name each metal" do
    assert_equal "Gold price unavailable for this date.",
                 zakah_gap_message(Zakah::Gap.new(reason: :missing_metal_quote, subject: :gold))
    assert_equal "Silver price unavailable for this date.",
                 zakah_gap_message(Zakah::Gap.new(reason: :missing_metal_quote, subject: :silver))
  end

  test "an unknown amount reads Unknown" do
    assert_equal I18n.t("zakah.unknown_amount"), zakah_amount(nil)
  end
end
