require "application_system_test_case"

class DashboardMasonryTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    # Only chart-free sections, so the morph below resizes no card: a chart
    # redraw would trip the resize observer and re-pack the grid by itself.
    hidden = PagesController::DASHBOARD_SECTION_LAYOUTS.keys - %w[balance_sheet investment_summary]
    @user.update!(preferences: (@user.preferences || {}).merge("dashboard_two_column" => true, "hidden_sections" => hidden))
    # Wide enough for the 2xl breakpoint, where the dashboard packs into two columns.
    page.current_window.resize_to(1700, 1400)
    sign_in @user
  end

  test "cards keep their masonry spans after a morph refresh" do
    wait_until { all_cards_spanned? }
    assert_equal 2, grid_column_count
    assert_equal %w[balance_sheet investment_summary], all("[data-controller~='dashboard-masonry'] > [data-section-key]").map { |card| card["data-section-key"] }.sort
    assert all_cards_spanned?, "expected every card to have a masonry span before the refresh"

    # The same call the sync toast makes; it morphs the page in place, so the
    # masonry controller stays connected.
    page.execute_script(<<~JS)
      document.addEventListener("turbo:morph", () => {
        document.documentElement.dataset.morphed = "true";
      }, { once: true });
      Turbo.visit(location.href, { action: "replace" });
    JS
    assert_selector "html[data-morphed='true']", visible: :all

    wait_until { all_cards_spanned? }
    assert all_cards_spanned?, "expected every card to have a masonry span after the refresh"
  end

  private
    def all_cards_spanned?
      page.evaluate_script(<<~JS)
        (() => {
          const cards = document.querySelectorAll("[data-controller~='dashboard-masonry'] > [data-section-key]");
          return cards.length > 1 && Array.from(cards).every((card) => card.dataset.masonrySpan && card.style.gridRowEnd);
        })()
      JS
    end

    def grid_column_count
      page.evaluate_script(<<~JS)
        getComputedStyle(document.querySelector("[data-controller~='dashboard-masonry']"))
          .gridTemplateColumns.split(" ").filter(Boolean).length
      JS
    end
end
