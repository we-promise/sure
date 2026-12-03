require "application_system_test_case"

class DashboardMasonryTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("dashboard_two_column" => true))
    # Wide enough for the 2xl breakpoint, where the dashboard packs into two columns.
    page.current_window.resize_to(1700, 1400)
    sign_in @user
  end

  test "cards keep their masonry spans after a morph refresh" do
    wait_until { all_cards_spanned? }
    assert_equal 2, grid_column_count
    assert all_cards_spanned?, "expected every card to have a masonry span before the refresh"

    # The same call the sync toast makes; it morphs the page in place, so the
    # masonry controller stays connected. Charts can redraw during the morph and
    # resize a card, which re-packs the grid by itself; stopping the resize
    # observation first stands in for a refresh where no card changes size.
    page.execute_script(<<~JS)
      const grid = document.querySelector("[data-controller~='dashboard-masonry']");
      window.Stimulus.getControllerForElementAndIdentifier(grid, "dashboard-masonry")._resizeObserver.disconnect();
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
