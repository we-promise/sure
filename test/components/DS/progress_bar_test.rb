require "test_helper"

class DS::ProgressBarTest < ViewComponent::TestCase
  test "renders a track and fill clamped to zero through one hundred" do
    render_inline(DS::ProgressBar.new(percent: 25, tone: :success))

    assert_selector "[data-testid='progress-bar-fill']", count: 1
    assert_equal "width: 25%; background-color: var(--color-success);", page.find("[data-testid='progress-bar-fill']")[:style]

    render_inline(DS::ProgressBar.new(percent: 140, tone: :warning))
    assert_equal "width: 100%; background-color: var(--color-warning);", page.find("[data-testid='progress-bar-fill']")[:style]

    render_inline(DS::ProgressBar.new(percent: -10, tone: :destructive))
    assert_no_selector "[data-testid='progress-bar-fill']"
  end

  test "keeps fractional width for the fill while flooring the aria value" do
    render_inline(DS::ProgressBar.new(percent: BigDecimal("6.00547"), label: "Usage"))

    assert_match(/width: 6\.00547%;/, page.find("[data-testid='progress-bar-fill']")[:style])
    assert_selector "[role='progressbar'][aria-valuenow='6'][aria-valuemin='0'][aria-valuemax='100'][aria-label='Usage']"
  end

  test "supports a labelled meter role and omits aria markup without a label" do
    render_inline(DS::ProgressBar.new(percent: 82, tone: :warning, role: "meter", label: "Credit limit used"))
    assert_selector "[role='meter'][aria-valuenow='82'][aria-label='Credit limit used']"

    render_inline(DS::ProgressBar.new(percent: 82))
    assert_no_selector "[role]"
  end

  test "unknown tones fall back to neutral" do
    assert_equal "var(--utility-bg-subdued)", DS::ProgressBar.new(percent: 1, tone: :bogus).fill_color
  end
end
