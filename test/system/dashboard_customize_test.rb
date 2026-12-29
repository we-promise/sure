require "application_system_test_case"

class DashboardCustomizeTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
  end

  test "hides a widget from the keyboard and adds it back" do
    sign_in @user
    visit root_path
    net_worth = I18n.t("pages.dashboard.net_worth_chart.title")

    click_on I18n.t("pages.dashboard.customize.start")
    find_button(I18n.t("pages.dashboard.customize.hide", title: net_worth)).send_keys(:enter)

    assert_no_selector "section[data-section-key='net_worth_chart']"
    add_widget = I18n.t("pages.dashboard.customize.add_widget_with_count", count: 1)
    assert_equal add_widget, page.evaluate_script("document.activeElement.textContent").strip

    page.send_keys(:enter)
    click_on net_worth
    assert_selector "section[data-section-key='net_worth_chart']"
    assert_equal "net_worth_chart", page.evaluate_script("document.activeElement.dataset.sectionKey")

    click_on I18n.t("pages.dashboard.customize.done")
    assert_no_button I18n.t("pages.dashboard.customize.hide", title: net_worth)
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

  test "widgets cannot be moved, resized or hidden outside customize mode" do
    sign_in @user
    visit root_path
    keys = all("section[data-section-key]").map { |section| section["data-section-key"] }
    assert_operator keys.size, :>, 1

    assert_no_selector "section[draggable='true'], section[tabindex], [data-controller~='sortable-list'], [data-controller~='dashboard-widget-size']"
    assert_no_selector "section form[action$='/hidden']"

    # The 800 ms hold that picks a widget up in customize mode.
    page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1];
      const section = document.querySelector("section[data-section-key]");
      const touch = new Touch({ identifier: 1, target: section, clientX: 50, clientY: 300 });
      section.dispatchEvent(new TouchEvent("touchstart", { bubbles: true, cancelable: true, touches: [touch], changedTouches: [touch] }));
      setTimeout(() => {
        section.dataset.heldOpacity = getComputedStyle(section).opacity;
        done();
      }, 1000);
    JS
    assert_selector "section[data-held-opacity='1']"
    assert_equal keys, all("section[data-section-key]").map { |section| section["data-section-key"] }
  end

  test "the column switch and a widget's width save in customize mode" do
    @user.update!(preferences: (@user.preferences || {}).merge("dashboard_two_column" => false))
    page.current_window.resize_to(1800, 1400)
    sign_in @user
    visit root_path(customize: true)
    half = I18n.t("pages.dashboard.widget_size.half")
    full = I18n.t("pages.dashboard.widget_size.full")
    assert_no_button half

    click_button I18n.t("pages.dashboard.customize.two_columns")
    assert_button half, minimum: 1
    assert_equal 2, page.evaluate_script(%(getComputedStyle(document.querySelector("[data-controller~='dashboard-masonry']")).gridTemplateColumns.split(" ").length))
    assert @user.reload.dashboard_two_column?
    selected = find("[data-testid='dashboard-edit-bar'] button[aria-pressed='true']")
    assert_not_equal selected.style("background-color").values, selected.style("color").values, "the selected column's label blends into its background"

    # Saving the width needs a csrf token; the test layout has no meta tag for it.
    page.execute_script(%(if (!document.querySelector("[name='csrf-token']")) { const m = document.createElement("meta"); m.name = "csrf-token"; m.content = "test"; document.head.append(m) }))
    within "section[data-section-key='net_worth_chart']" do
      click_button full
      assert_selector "button[aria-pressed='true']", text: full
    end
    assert_selector "section[data-section-key='net_worth_chart'].\\32xl\\:col-span-2"
    wait_until { @user.reload.dashboard_section_width("net_worth_chart") == "full" }
    assert_equal "full", @user.dashboard_section_width("net_worth_chart")

    click_button I18n.t("pages.dashboard.customize.one_column")
    assert_no_button half
    assert_not @user.reload.dashboard_two_column?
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
