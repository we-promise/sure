require "test_helper"

class PortfoliosAllocationTableViewTest < ActionView::TestCase
  include PortfoliosHelper

  setup do
    @statement = InvestmentStatement.new(users(:family_admin).family, user: users(:family_admin))
    @segment = InvestmentStatement.const_get(:AllocationSegment).new(id: "sec-1", name: "A share", amount: Money.new(1, "USD"), weight: 100)
  end

  test "the deepest level marks its rows as grandchildren" do
    render partial: "portfolios/allocation_table",
           locals: { statement: @statement, segments: [ @segment ], by: "security", parent: nil, depth: 2, parent_name: "Equity" }

    assert_select "[data-portfolio-grandchild='sec-1']", count: 1
  end

  # On a phone the table is narrower than its columns: below its own @sm
  # container width the figure columns hide and each row lists them under its
  # name. Wider, the columns show as before.
  test "a row stacks its figures under the name in a narrow table" do
    render partial: "portfolios/allocation_table",
           locals: { statement: @statement, segments: [ @segment ], by: "security", parent: nil }

    assert_select "#portfolio-allocation-table[class~='@container']", count: 1
    assert_equal [ false, true, true ], css_select("thead th").map { |th| th["class"].split.include?("@sm:table-cell") }
    assert_select "tbody tr > td.hidden[class~='@sm:table-cell']", count: 2

    figures = css_select("tbody tr > th[scope=row] dl[class~='@sm:hidden']")
    assert_equal 1, figures.size
    assert_equal [ I18n.t("portfolios.allocation.value"), I18n.t("portfolios.allocation.weight") ], css_select(figures.first, "dt").map { |dt| dt.text.squish }
    assert_equal [ "$1.00", "100.0%" ], css_select(figures.first, "dd").map { |dd| dd.text.squish }
  end

  # A level below the three the markup names has no marker; it raises rather
  # than render rows whose data attribute says nothing.
  test "a level deeper than the ladder raises" do
    error = assert_raises(ActionView::Template::Error) do
      render partial: "portfolios/allocation_table",
             locals: { statement: @statement, segments: [ @segment ], by: "security", parent: nil, depth: 3, parent_name: "Equity" }
    end

    assert_kind_of IndexError, error.cause
  end
end
