require "application_system_test_case"

# A single-column dashboard card on a desktop-width window is narrower than the
# viewport breakpoints assume, so widget layouts must follow the card's width.
class DashboardNarrowCardsTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    create_transaction(account: @user.family.accounts.first, name: "Salary", amount: -100_000, category: categories(:income))
  end

  test "month and account controls stay inside narrow cards" do
    visit_dashboard_at 1100

    %w[cashflow-donut-section money-flow-section].each do |id|
      assert_equal 0, overflow_px("##{id}"), "#{id} header spills past its card"
    end
  end

  test "investment activity totals stay inside their columns in a narrow card" do
    visit_dashboard_at 1100

    spill = page.evaluate_script(<<~JS)
      Math.max(0, ...Array.from(document.querySelectorAll("#investment-summary .grid > *")).flatMap((col) => {
        const right = col.getBoundingClientRect().right;
        return Array.from(col.querySelectorAll("*")).map((el) => Math.round(el.getBoundingClientRect().right - right));
      }))
    JS
    assert_operator spill, :<=, 1, "investment activity totals spill into the next column"
  end

  test "full-width money flow stacks its chart and summary when the card is narrow" do
    @user.update!(preferences: (@user.preferences || {}).merge("dashboard_section_layout" => { "money_flow" => { "col_span" => "full" } }))
    visit_dashboard_at 1300

    assert_equal 0, overflow_px("#money-flow-section", header_only: false)
  end

  private

    def visit_dashboard_at(width)
      sign_in @user
      page.current_window.resize_to(width, 1000)
      visit root_path
      assert_selector "#cashflow-donut-section"
    end

    def overflow_px(selector, header_only: true)
      page.evaluate_script(<<~JS)
        (() => {
          const card = document.querySelector(#{selector.to_json});
          const scope = #{header_only} ? card.firstElementChild : card;
          const right = card.getBoundingClientRect().right;
          const over = Math.max(0, ...Array.from(scope.querySelectorAll("*")).map((el) => el.getBoundingClientRect().right - right));
          return over > 1 ? Math.round(over) : 0;
        })()
      JS
    end
end
