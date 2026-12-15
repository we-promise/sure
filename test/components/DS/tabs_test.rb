require "test_helper"

class DS::TabsTest < ViewComponent::TestCase
  test "renders the active tab's panel and hides the others" do
    render_inline(DS::Tabs.new(active_tab: "tab2")) do |tabs|
      tabs.with_nav do |nav|
        nav.with_btn(id: "tab1", label: "Tab 1")
        nav.with_btn(id: "tab2", label: "Tab 2")
      end
      tabs.with_panel(tab_id: "tab1") { "Panel 1" }
      tabs.with_panel(tab_id: "tab2") { "Panel 2" }
    end

    assert_selector '[role="tabpanel"][data-id="tab1"].hidden'
    assert_selector '[role="tabpanel"][data-id="tab2"]:not(.hidden)'
    assert_selector '[role="tab"][data-id="tab2"][aria-selected="true"]'
    assert_selector '[role="tab"][data-id="tab1"][aria-selected="false"]'
  end

  test "falls back to the first panel when active_tab matches none" do
    render_inline(DS::Tabs.new(active_tab: "nope")) do |tabs|
      tabs.with_nav do |nav|
        nav.with_btn(id: "tab1", label: "Tab 1")
        nav.with_btn(id: "tab2", label: "Tab 2")
      end
      tabs.with_panel(tab_id: "tab1") { "Panel 1" }
      tabs.with_panel(tab_id: "tab2") { "Panel 2" }
    end

    # No panel is hidden: the first panel is shown as a fallback.
    assert_selector '[role="tabpanel"][data-id="tab1"]:not(.hidden)'
    assert_selector '[role="tabpanel"][data-id="tab2"].hidden'
    # The first tab is keyboard-focusable and selected.
    assert_selector '[role="tab"][data-id="tab1"][aria-selected="true"]'
    assert_selector '[role="tab"][data-id="tab1"][tabindex="0"]'
  end

  test "keeps the provided active tab when it matches a registered panel" do
    render_inline(DS::Tabs.new(active_tab: "tab1")) do |tabs|
      tabs.with_nav do |nav|
        nav.with_btn(id: "tab1", label: "Tab 1")
        nav.with_btn(id: "tab2", label: "Tab 2")
      end
      tabs.with_panel(tab_id: "tab1") { "Panel 1" }
      tabs.with_panel(tab_id: "tab2") { "Panel 2" }
    end

    assert_selector '[role="tabpanel"][data-id="tab1"]:not(.hidden)'
    assert_selector '[role="tabpanel"][data-id="tab2"].hidden'
    assert_selector '[role="tab"][data-id="tab1"][aria-selected="true"]'
  end

  test "blank active_tab falls back to the first panel" do
    render_inline(DS::Tabs.new(active_tab: nil)) do |tabs|
      tabs.with_nav do |nav|
        nav.with_btn(id: "tab1", label: "Tab 1")
        nav.with_btn(id: "tab2", label: "Tab 2")
      end
      tabs.with_panel(tab_id: "tab1") { "Panel 1" }
      tabs.with_panel(tab_id: "tab2") { "Panel 2" }
    end

    assert_selector '[role="tabpanel"][data-id="tab1"]:not(.hidden)'
    assert_selector '[role="tabpanel"][data-id="tab2"].hidden'
  end
end
