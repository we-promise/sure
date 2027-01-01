require "application_system_test_case"

class DashboardCustomizeTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
  end

  test "hides a widget from the keyboard and adds it back" do
    sign_in @user
    visit root_path
    page.execute_script("window.notReloaded = true")
    net_worth = I18n.t("pages.dashboard.net_worth_chart.title")

    click_on I18n.t("pages.dashboard.customize.start")
    assert_current_path root_path(customize: true)
    find_button(I18n.t("pages.dashboard.customize.hide", title: net_worth)).send_keys(:enter)

    assert_no_selector "section[data-section-key='net_worth_chart']"
    add_widget = I18n.t("pages.dashboard.customize.add_widget_with_count", count: 1)
    assert_selector "button:focus", text: add_widget

    page.send_keys(:enter)
    click_on net_worth
    assert_selector "section[data-section-key='net_worth_chart']:focus"

    click_on I18n.t("pages.dashboard.customize.done")
    assert_no_button I18n.t("pages.dashboard.customize.hide", title: net_worth)
    assert_current_path root_path
    assert_selector "section[draggable='false']", minimum: 1
    assert_no_selector "section[draggable='true']"
    assert page.evaluate_script("window.notReloaded"), "customizing the dashboard reloaded the page"
  end

  test "a widget moved with the keyboard keeps its new place" do
    sign_in @user
    visit root_path(customize: true)
    first, second = all("section[data-section-key]").first(2).map { |section| section["data-section-key"] }
    record_saved_section_order

    find("section[data-section-key='#{first}']").send_keys(:enter)
    page.send_keys(:arrow_down)
    page.send_keys(:enter)

    assert_selector "html[data-order-saved='200']"
    saved_order = @user.reload.dashboard_section_order
    assert_operator saved_order.index(second), :<, saved_order.index(first)
  end

  test "a widget dropped on the lower half of the last widget moves to the end" do
    sign_in @user
    visit root_path(customize: true)
    keys = all("section[data-section-key]").map { |section| section["data-section-key"] }
    record_saved_section_order

    page.execute_script(<<~JS, keys.first, keys.last)
      const [draggedKey, targetKey] = arguments;
      const dragged = document.querySelector(`section[data-section-key='${draggedKey}']`);
      const target = document.querySelector(`section[data-section-key='${targetKey}']`);
      const box = target.getBoundingClientRect();
      const point = { clientX: box.left + box.width / 2, clientY: box.bottom - 5 };
      const dataTransfer = new DataTransfer();
      dragged.dispatchEvent(new DragEvent("dragstart", { bubbles: true, dataTransfer }));
      target.dispatchEvent(new DragEvent("dragover", { bubbles: true, cancelable: true, dataTransfer, ...point }));
      target.dispatchEvent(new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer, ...point }));
      dragged.dispatchEvent(new DragEvent("dragend", { bubbles: true, dataTransfer }));
    JS

    assert_selector "html[data-order-saved='200']"
    assert_equal keys.drop(1) + [ keys.first ], @user.reload.dashboard_section_order.select { |key| keys.include?(key) }
  end

  test "a drop that did not start on a widget changes nothing" do
    sign_in @user
    visit root_path(customize: true)
    keys = all("section[data-section-key]").map { |section| section["data-section-key"] }
    record_saved_section_order

    # One finished widget drag, then a file or text dragged in from outside.
    page.execute_script(<<~JS, keys.first, keys.last)
      const [draggedKey, targetKey] = arguments;
      const dragged = document.querySelector(`section[data-section-key='${draggedKey}']`);
      const target = document.querySelector(`section[data-section-key='${targetKey}']`);
      const box = target.getBoundingClientRect();
      const point = { clientX: box.left + box.width / 2, clientY: box.top + 5 };
      const drag = (element, type, init = {}) =>
        element.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: new DataTransfer(), ...init }));
      drag(dragged, "dragstart");
      drag(dragged, "dragend");
      drag(target, "dragover", point);
      drag(target, "drop", point);
    JS

    assert_equal keys, all("section[data-section-key]").map { |section| section["data-section-key"] }
    assert_no_text "null"
    assert_nil page.evaluate_script("document.documentElement.dataset.orderRequests")
  end

  test "the column switch and a widget's width save in customize mode" do
    @user.update!(preferences: (@user.preferences || {}).merge("dashboard_two_column" => false))
    page.current_window.resize_to(1800, 1400)
    sign_in @user
    visit root_path(customize: true)
    half = I18n.t("pages.dashboard.widget_size.half")
    full = I18n.t("pages.dashboard.widget_size.full")
    assert_no_button half

    # Saving needs a csrf token; the test layout has no meta tag for it.
    page.execute_script(%(if (!document.querySelector("[name='csrf-token']")) { const m = document.createElement("meta"); m.name = "csrf-token"; m.content = "test"; document.head.append(m) }))
    click_button I18n.t("pages.dashboard.customize.two_columns")
    assert_button half, minimum: 1
    assert_equal 2, page.evaluate_script(%(getComputedStyle(document.querySelector("[data-controller~='dashboard-masonry']")).gridTemplateColumns.split(" ").length))
    wait_until { @user.reload.dashboard_two_column? }
    assert @user.dashboard_two_column?
    selected = find("[data-testid='dashboard-edit-bar'] button[aria-pressed='true']")
    assert_not_equal selected.style("background-color").values, selected.style("color").values, "the selected column's label blends into its background"

    within "section[data-section-key='net_worth_chart']" do
      click_button full
      assert_selector "button[aria-pressed='true']", text: full
    end
    assert_equal "span 2", find("section[data-section-key='net_worth_chart']").style("grid-column-end")["grid-column-end"]
    wait_until { @user.reload.dashboard_section_width("net_worth_chart") == "full" }
    assert_equal "full", @user.dashboard_section_width("net_worth_chart")

    click_button I18n.t("pages.dashboard.customize.one_column")
    assert_no_button half
    wait_until { !@user.reload.dashboard_two_column? }
    assert_not @user.dashboard_two_column?
  end

  test "the height popover resizes a widget and closes" do
    page.current_window.resize_to(1300, 1000)
    sign_in @user
    visit root_path(customize: true)

    within "section[data-section-key='net_worth_chart']" do
      click_button I18n.t("pages.dashboard.widget_size.label")
      click_button I18n.t("pages.dashboard.widget_size.tall")
      assert_no_button I18n.t("pages.dashboard.widget_size.tall")
    end
    assert_selector "section[data-section-key='net_worth_chart'][style*='416px']"
  end

  test "a narrower window says why two columns are not available" do
    page.current_window.resize_to(1300, 1000)
    sign_in @user
    visit root_path(customize: true)

    assert_text I18n.t("pages.dashboard.customize.two_columns_narrow")
    assert_button I18n.t("pages.dashboard.customize.two_columns"), disabled: true
  end
end
