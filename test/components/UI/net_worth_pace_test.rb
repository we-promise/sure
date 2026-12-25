require "test_helper"

class UI::NetWorthPaceTest < ViewComponent::TestCase
  setup do
    @balance_sheet = BalanceSheet.new(families(:empty))
    @period = Period.custom(start_date: Date.current - 29, end_date: Date.current)
  end

  test "shows velocity and momentum per month with their signs" do
    stub_pace(velocity: 1_234.5, momentum: -120)

    render_inline component

    assert_equal [ "Velocity", "+$1,234.50 / month", "Momentum", "−$120.00 / month" ], page.all("p").map(&:text)
  end

  test "an amount that rounds to zero carries no sign" do
    stub_pace(velocity: 0.004, momentum: -0.004)

    render_inline component

    assert_equal [ "$0.00 / month", "$0.00 / month" ], figures
  end

  test "an amount that rounds to a cent keeps its sign" do
    stub_pace(velocity: 0.005, momentum: -0.005)

    render_inline component

    assert_equal [ "+$0.01 / month", "−$0.01 / month" ], figures
  end

  test "blurs both figures in privacy mode, not their labels" do
    stub_pace(velocity: 500, momentum: 20)

    render_inline component

    assert_equal [ "+$500.00 / month", "+$20.00 / month" ], figures
  end

  test "labels are translated" do
    stub_pace(velocity: 500, momentum: 20)

    I18n.with_locale(:de) { render_inline component }

    assert_selector "p", text: "Tempo"
    assert_selector "p", text: "Dynamik"
    assert_selector "p", text: "/ Monat", count: 2
  end

  test "momentum is left out when it is withheld, velocity stays" do
    stub_pace(velocity: 500, momentum: nil)

    render_inline component

    assert_equal [ "Velocity", "+$500.00 / month" ], page.all("p").map(&:text)
  end

  test "a pace of zero is shown, not taken for a withheld one" do
    stub_pace(velocity: 0, momentum: 0)

    render_inline component

    assert_equal 2, figures.size
  end

  test "renders nothing when velocity is withheld" do
    stub_pace(velocity: nil, momentum: nil)

    render_inline component

    assert_not component.render?
    assert_no_selector "[data-net-worth-pace]"
  end

  private
    def component
      UI::NetWorthPace.new(balance_sheet: @balance_sheet, period: @period)
    end

    def figures
      page.all("p.privacy-sensitive").map(&:text)
    end

    def stub_pace(velocity:, momentum:)
      BalanceSheet::NetWorthVelocity.any_instance.stubs(:velocity).returns(velocity && Money.new(velocity, "USD"))
      BalanceSheet::NetWorthVelocity.any_instance.stubs(:momentum).returns(momentum && Money.new(momentum, "USD"))
    end
end
