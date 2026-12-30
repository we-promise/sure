require "test_helper"

class PortfoliosHelperTest < ActionView::TestCase
  include ApplicationHelper
  include PortfoliosHelper

  test "a holdings header flips its own direction and opens another column on its natural one" do
    active = { active_sort: "value", active_dir: "desc" }

    assert_equal portfolio_path(sort: "value", dir: "asc"), holdings_sort_link("value", **active)
    assert_equal portfolio_path(sort: "value", dir: "desc"), holdings_sort_link("value", active_sort: "value", active_dir: "asc")
    assert_equal portfolio_path(sort: "name", dir: "asc"), holdings_sort_link("name", **active)
    assert_equal portfolio_path(sort: "weight", dir: "desc"), holdings_sort_link("weight", **active)
  end

  # A custom date range lives only in the request, so a header link that
  # dropped it would reload the page on the user's default period.
  test "a holdings header link keeps the page's period" do
    controller.params.merge!(start_date: "2026-01-01", end_date: "2026-06-30", page: "2")

    assert_equal portfolio_path(start_date: "2026-01-01", end_date: "2026-06-30", sort: "value", dir: "asc"),
                 holdings_sort_link("value", active_sort: "value", active_dir: "desc")
  end

  # A named period is not carried: Periodable saves a `period` param as the
  # user's default, so a sort link would re-save it, overwriting a default
  # changed meanwhile in another tab. The page shows the default anyway.
  test "a holdings header link does not carry a named period" do
    controller.params.merge!(period: "last_year")

    assert_equal portfolio_path(sort: "value", dir: "asc"),
                 holdings_sort_link("value", active_sort: "value", active_dir: "desc")
  end

  test "only the active holdings column carries an aria-sort value" do
    assert_equal "ascending", holdings_aria_sort("name", active_sort: "name", active_dir: "asc")
    assert_equal "descending", holdings_aria_sort("name", active_sort: "name", active_dir: "desc")
    assert_nil holdings_aria_sort("value", active_sort: "name", active_dir: "asc")
    assert_nil holdings_aria_sort(nil, active_sort: "name", active_dir: "asc")
  end

  # A KPI card's hint. Three branches a regression would break
  # silently: the plain label when nothing was excluded, the singular and
  # plural disclosure, and the concatenation that keeps the label in front
  # of it.
  class KpiHintTest < ActionView::TestCase
    include PortfoliosHelper

    setup { @period = Period.current_month }

    test "no disclosure when everything converted" do
      assert_equal @period.comparison_label, kpi_hint(@period.comparison_label, 0)
      assert_equal @period.comparison_label, kpi_hint(@period.comparison_label, nil)
    end

    test "one excluded account reads in the singular" do
      hint = kpi_hint(@period.comparison_label, 1)

      assert_includes hint, @period.comparison_label, "the comparison label was dropped"
      assert_match(/1 account/, hint)
      assert_no_match(/accounts/, hint, "singular count used the plural string")
    end

    test "more than one reads in the plural, with the count" do
      hint = kpi_hint(@period.comparison_label, 3)

      assert_includes hint, @period.comparison_label
      assert_match(/3 accounts/, hint)
    end

    test "an account left out for an unpriced transfer out is named apart from one with no rate" do
      label = @period.comparison_label

      assert_equal label, kpi_hint(label, 0, 0)
      assert_equal "#{label} · excludes 1 account with an unpriced transfer out", kpi_hint(label, 0, 1)
      assert_equal "#{label} · excludes 1 account with no exchange rate · excludes 2 accounts with an unpriced transfer out",
                   kpi_hint(label, 1, 2)
    end

    test "the unpriced transfer out reason reads in German" do
      I18n.with_locale(:de) do
        assert_equal "Zeitraum · 1 Konto mit unbewertetem ausgehendem Depotübertrag ausgeschlossen", kpi_hint("Zeitraum", 0, 1)
        assert_equal "Zeitraum · 3 Konten mit unbewertetem ausgehendem Depotübertrag ausgeschlossen", kpi_hint("Zeitraum", 0, 3)
      end
    end
  end

  class KpiPartialHintsTest < ActionView::TestCase
    include PortfoliosHelper

    test "the day change hint appears only when a position is left out" do
      assert_nil kpi_day_change_hint([ 3, 3 ])
      assert_nil kpi_day_change_hint([ 0, 0 ])
      assert_equal I18n.t("portfolios.kpi_row.day_change_partial", covered: 2, total: 3), kpi_day_change_hint([ 2, 3 ])
    end

    test "the unrealised hint appears only when a position has no cost basis" do
      assert_nil kpi_unrealized_hint(0)
      assert_equal "excludes 1 position with no cost basis", kpi_unrealized_hint(1)
      assert_equal "excludes 2 positions with no cost basis", kpi_unrealized_hint(2)
    end

    test "the unrealised hint also counts positions with no exchange rate" do
      assert_nil kpi_unrealized_hint(0, 0)
      assert_equal "excludes 1 position with no exchange rate", kpi_unrealized_hint(0, 1)
      assert_equal "excludes 1 position with no cost basis · excludes 2 positions with no exchange rate", kpi_unrealized_hint(1, 2)
    end
  end

  test "a revaluation is neutral when an account's flows are not on record" do
    assert_equal "text-primary", portfolio_driver_amount_class(:revaluations, BigDecimal(-1), flows_known: false)
    assert_equal "text-primary", portfolio_driver_amount_class(:revaluations, BigDecimal(1), flows_known: false)
    assert_equal "text-destructive", portfolio_driver_amount_class(:market, BigDecimal(-1), flows_known: false)
  end

  test "driver amounts colour performance by direction and leave flows neutral" do
    %i[income fees market revaluations fx_effect].each do |key|
      assert_equal "text-success", portfolio_driver_amount_class(key, BigDecimal(1), flows_known: true), key
      assert_equal "text-destructive", portfolio_driver_amount_class(key, BigDecimal(-1), flows_known: true), key
      assert_equal "text-primary", portfolio_driver_amount_class(key, BigDecimal(0), flows_known: true), key
    end

    %i[external_net composition unexplained].each do |key|
      assert_equal "text-primary", portfolio_driver_amount_class(key, BigDecimal(1), flows_known: true), key
      assert_equal "text-primary", portfolio_driver_amount_class(key, BigDecimal(-1), flows_known: true), key
    end
  end

  test "a gap above the target has a plus, one below a minus, and none has no sign" do
    { "10" => %w[+10.00 +$250.00], "-10" => %w[-10.00 -$250.00], "0" => %w[0.00 $0.00] }.each do |points, (shown, money)|
      row = Portfolio::Drift::Row.new(bucket: "equity", target: 60, actual: 60 + points.to_i, gap_points: points.to_d,
                                      gap_amount: Money.new(points.to_d * 25, "USD"), status: :in_band)

      assert_equal [ I18n.t("portfolios.targets.points", points: shown), money ], target_gap_figures(row)
    end
  end

  # A gap under half a hundredth of a point is stored as a negative zero.
  test "a gap that rounds to no points still shows which way the money is" do
    row = Portfolio::Drift::Row.new(bucket: "equity", target: 60, actual: 60, gap_points: "-0.001".to_d.round(2),
                                    gap_amount: Money.new(-10, "USD"), status: :in_band)

    assert_equal [ I18n.t("portfolios.targets.points", points: "0.00"), "-$10.00" ], target_gap_figures(row)
  end

  test "a weight goes into its input without trailing decimals, and an unreadable one leaves it empty" do
    assert_equal "60", target_input_value("60.0".to_d).to_s
    assert_equal "60.5", target_input_value("60.5".to_d).to_s
    assert_nil target_input_value(nil)
  end
end
