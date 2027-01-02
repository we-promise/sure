require "test_helper"

class PortfoliosHelperTest < ActionView::TestCase
  include ApplicationHelper
  include PortfoliosHelper

  test "a holdings header flips its own direction and opens another column on its natural one" do
    active = { active_sort: "value", active_dir: "desc", by: nil }

    assert_equal portfolio_path(sort: "value", dir: "asc"), holdings_sort_link("value", **active)
    assert_equal portfolio_path(sort: "value", dir: "desc"), holdings_sort_link("value", active_sort: "value", active_dir: "asc", by: nil)
    assert_equal portfolio_path(sort: "name", dir: "asc"), holdings_sort_link("name", **active)
    assert_equal portfolio_path(sort: "weight", dir: "desc"), holdings_sort_link("weight", **active)
  end

  # The controller has already reduced the query string to the whitelists, so
  # the links use the sort and grouping they are given and never re-read
  # those from params.
  test "a holdings sort link carries the grouping it is given, not the one in params" do
    params[:by] = "currency"

    assert_equal portfolio_path(by: "kind", sort: "value", dir: "asc"),
      holdings_sort_link("value", active_sort: "value", active_dir: "desc", by: "kind")
  end

  test "a grouping link carries the sort it is given, not the one in params" do
    params[:sort] = "weight"
    params[:dir] = "asc"

    assert_equal portfolio_path(by: "currency", sort: "name", dir: "desc"),
      allocation_grouping_link("currency", sort: "name", dir: "desc")
  end

  test "a value the controller dropped never reaches a link from params" do
    params.merge!(by: "drop table", sort: "drop table", dir: "sideways")

    assert_equal portfolio_path(sort: "value", dir: "asc"),
      holdings_sort_link("value", active_sort: "value", active_dir: "desc", by: nil)
    assert_equal portfolio_path(by: "currency"), allocation_grouping_link("currency", sort: nil, dir: nil)
  end

  # The grouping picker is one more portfolio link, so it keeps the custom
  # range and the account filter as the holdings headers do.
  test "a grouping link keeps the page's custom range and account filter" do
    controller.params.merge!(start_date: "2026-01-01", end_date: "2026-06-30", account_id: "acct-1", period: "last_year")

    assert_equal portfolio_path(start_date: "2026-01-01", end_date: "2026-06-30", account_id: "acct-1", by: "kind", sort: "name", dir: "asc"),
                 allocation_grouping_link("kind", sort: "name", dir: "asc")
  end

  # Picking an account keeps the grouping, but only a whitelisted one.
  test "an account filter link keeps a whitelisted grouping and drops any other" do
    controller.params.merge!(by: "kind")
    assert_equal portfolio_path(by: "kind", account_id: "acct-1"), portfolio_account_filter_path(Struct.new(:id).new("acct-1"))

    controller.params.merge!(by: "drop table")
    assert_equal portfolio_path(account_id: "acct-1"), portfolio_account_filter_path(Struct.new(:id).new("acct-1"))
  end

  # A custom date range lives only in the request, so a header link that
  # dropped it would reload the page on the user's default period.
  test "a holdings header link keeps the page's period" do
    controller.params.merge!(start_date: "2026-01-01", end_date: "2026-06-30", page: "2")

    assert_equal portfolio_path(start_date: "2026-01-01", end_date: "2026-06-30", sort: "value", dir: "asc"),
                 holdings_sort_link("value", active_sort: "value", active_dir: "desc", by: nil)
  end

  # A named period is not carried: Periodable saves a `period` param as the
  # user's default, so a sort link would re-save it, overwriting a default
  # changed meanwhile in another tab. The page shows the default anyway.
  test "a holdings header link does not carry a named period" do
    controller.params.merge!(period: "last_year")

    assert_equal portfolio_path(sort: "value", dir: "asc"),
                 holdings_sort_link("value", active_sort: "value", active_dir: "desc", by: nil)
  end

  test "only the active holdings column carries an aria-sort value" do
    assert_equal "ascending", holdings_aria_sort("name", active_sort: "name", active_dir: "asc")
    assert_equal "descending", holdings_aria_sort("name", active_sort: "name", active_dir: "desc")
    assert_nil holdings_aria_sort("value", active_sort: "name", active_dir: "asc")
    assert_nil holdings_aria_sort(nil, active_sort: "name", active_dir: "asc")
  end

  test "allocation colours come from the shared chart palette and wrap around" do
    assert_equal Category::COLORS.first, allocation_color(0)
    assert_equal Category::COLORS.first, allocation_color(Category::COLORS.size)
    assert_equal Category::COLORS.last, allocation_color(Category::COLORS.size - 1)
  end

  test "allocation segments serialise to the donut chart's contract" do
    segment = InvestmentStatement.const_get(:AllocationSegment).new(id: "USD", name: "USD", amount: Money.new(1234.567, "USD"), weight: 61.234)

    json = JSON.parse(allocation_segments_json([ segment ], currency: "USD"))

    assert_equal [ { "id" => "0-usd", "name" => "USD", "amount" => 1234.567, "currency" => "USD", "percentage" => 61.2, "color" => Category::COLORS.first } ], json
  end

  # The donut reads amounts in the family currency's own precision, so a
  # bitcoin segment smaller than a cent keeps its arc.
  test "allocation segment amounts keep the currency's precision" do
    segment = InvestmentStatement.const_get(:AllocationSegment).new(id: "sats", name: "sats", amount: Money.new(BigDecimal("0.00012345"), "BTC"), weight: 1)

    json = JSON.parse(allocation_segments_json([ segment ], currency: "BTC"))

    assert_equal 0.00012345, json.first["amount"]
  end

  test "a positive segment worth less than a cent keeps a positive amount" do
    segment = InvestmentStatement.const_get(:AllocationSegment).new(id: "dust", name: "dust", amount: Money.new(BigDecimal("0.001"), "USD"), weight: 0)

    json = JSON.parse(allocation_segments_json([ segment ], currency: "USD"))

    assert_equal 0.001, json.first["amount"]
  end

  test "a segment's label is translated in its grouping's vocabulary, by id for unclassified" do
    segment = ->(id, name = id) { InvestmentStatement.const_get(:AllocationSegment).new(id: id, name: name, amount: Money.new(1, "USD"), weight: 1) }

    assert_equal I18n.t("portfolios.allocation.kinds.standard"), allocation_segment_name(segment.call("standard"), "kind")
    assert_equal I18n.t("portfolios.allocation.asset_classes.equity"), allocation_segment_name(segment.call("equity"), "asset_class")
    assert_equal I18n.t("portfolios.allocation.unclassified"), allocation_segment_name(segment.call(InvestmentStatement::UNCLASSIFIED), "sector")
    assert_equal "Technology", allocation_segment_name(segment.call("Technology"), "sector"), "provider free text is shown as it comes"
    assert_equal "unclassified", allocation_segment_name(segment.call("sec-1", "unclassified"), "security"),
      "a security named unclassified keeps its own name"
    assert_equal "mars", allocation_segment_name(segment.call("mars"), "region"), "an unknown region shows its value, not a missing translation"
  end

  test "a sub-class below an asset class is limited to that class; other levels carry the parent" do
    segment = InvestmentStatement.const_get(:AllocationSegment).new(id: "equity", name: "equity", amount: Money.new(1, "USD"), weight: 1)

    assert_equal "asset_sub_class", allocation_child_grouping("asset_class")
    assert_equal "security", allocation_child_grouping("asset_sub_class")
    assert_equal "equity", allocation_child_parent("asset_class", segment, nil)
    assert_equal "liquidity", allocation_child_parent("asset_sub_class", segment, "liquidity")
    assert_nil allocation_child_parent("asset_sub_class", segment, nil)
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
