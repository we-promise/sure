require "application_system_test_case"

# On a phone the bottom bar is the only navigation. Each entry keeps a minimum
# tap width; when the entries don't fit the screen the bar scrolls sideways,
# and when they do it spreads them across the width as before.
class MobileBottomNavScrollTest < ApplicationSystemTestCase
  # min-w-18: 4.5rem at the default 16px root size.
  MIN_ENTRY_WIDTH = 72

  setup do
    @user = users(:family_admin)
    page.driver.browser.manage.window.resize_to(390, 844)
  end

  test "with seven entries the bar scrolls sideways and every entry keeps its tap width" do
    set_preview(true)
    @user.family.update!(assistant_type: "builtin")
    sign_in @user
    visit root_path
    assert_selector "#{BAR} a[href='#{chats_path}']", visible: :all

    bar = measure_bar
    assert_operator bar["scrollWidth"], :>, bar["clientWidth"], "the bar does not overflow: #{bar.inspect}"
    bar["entries"].each do |entry|
      assert_operator entry["width"], :>=, MIN_ENTRY_WIDTH, "#{entry["href"]} is narrower than its tap width: #{bar.inspect}"
    end
    first = bar["entries"].first
    assert_operator first["left"], :>=, bar["left"], "the first entry starts off-screen, out of scroll reach: #{bar.inspect}"
    # Engine-independent: Chrome start-aligns justify-around on negative free
    # space, but other engines center it, so the row must never be narrower
    # than its entries.
    assert_operator bar["rowWidth"], :>=, bar["rowContentWidth"], "the entries overflow their row: #{bar.inspect}"

    last = scroll_last_entry_into_view
    assert_operator last["left"], :>=, last["barLeft"], "the last entry is cut off after scrolling: #{last.inspect}"
    assert_operator last["right"], :<=, last["barRight"], "the last entry is cut off after scrolling: #{last.inspect}"

    assert_equal [ root_path, transactions_path, bills_path, reports_path, plan_path, portfolio_path, chats_path ],
                 bar["entries"].map { |entry| entry["href"] }
  end

  # The bar clips both axes once it scrolls, and the focus ring is an outline
  # drawn just outside each entry, so every entry needs that much room inside
  # the bar's clip.
  test "a focused entry's focus ring is not clipped by the scrolling bar" do
    set_preview(true)
    @user.family.update!(assistant_type: "builtin")
    sign_in @user
    visit root_path
    assert_selector "#{BAR} a[href='#{chats_path}']", visible: :all

    first = focus_entry(:first)
    page.save_screenshot(Rails.root.join("tmp/screenshots/bottom-bar-390-focus-first.png"))
    assert first["focusVisible"], "the first entry does not show its focus ring: #{first.inspect}"
    %w[top bottom left].each do |side|
      assert_operator first["room"][side], :>=, first["ring"], "the first entry's focus ring is clipped at the #{side}: #{first.inspect}"
    end

    last = focus_entry(:last)
    %w[top bottom right].each do |side|
      assert_operator last["room"][side], :>=, last["ring"], "the last entry's focus ring is clipped at the #{side}: #{last.inspect}"
    end
  end

  test "with four entries the bar fits the screen and spreads them across it" do
    set_preview(false)
    @user.family.update!(assistant_type: "mcp_only")
    sign_in @user
    visit root_path
    assert_selector "#{BAR} a", count: 4

    bar = measure_bar
    assert_equal bar["clientWidth"], bar["scrollWidth"], "the bar overflows with four entries: #{bar.inspect}"

    entries = bar["entries"]
    leading = entries.first["left"] - bar["left"]
    trailing = bar["right"] - entries.last["right"]
    # Spread around: the room before the first entry matches the room after
    # the last one, and both are more than a sliver.
    assert_in_delta leading, trailing, 2, "the entries are not spread across the bar: #{bar.inspect}"
    assert_operator leading, :>, 10, "the entries are packed to one side: #{bar.inspect}"
  end

  private
    BAR = "nav[data-viewport-target='bottomNav']".freeze

    def set_preview(enabled)
      @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => enabled))
    end

    def measure_bar
      page.evaluate_script(<<~JS)
        (() => {
          const nav = document.querySelector("#{BAR}");
          nav.scrollLeft = 0;
          const box = nav.getBoundingClientRect();
          const row = nav.querySelector("a").parentElement;
          return {
            rowWidth: row.getBoundingClientRect().width,
            rowContentWidth: row.scrollWidth,
            scrollWidth: nav.scrollWidth,
            clientWidth: nav.clientWidth,
            left: box.left,
            right: box.right,
            entries: Array.from(nav.querySelectorAll("a")).map((a) => {
              const r = a.getBoundingClientRect();
              return { href: a.getAttribute("href"), left: r.left, right: r.right, width: r.width };
            })
          };
        })()
      JS
    end

    # Focuses an entry (the browser scrolls it into view as a keyboard user's
    # Tab would) and measures the room between it and the bar's clip edges
    # against the width of its focus ring.
    def focus_entry(which)
      page.evaluate_script(<<~JS)
        (() => {
          const nav = document.querySelector("#{BAR}");
          nav.scrollLeft = 0;
          const links = nav.querySelectorAll("a");
          const link = links[#{which == :first ? 0 : "links.length - 1"}];
          link.focus();
          const style = getComputedStyle(link);
          const box = nav.getBoundingClientRect();
          const clip = {
            top: box.top + nav.clientTop,
            left: box.left + nav.clientLeft,
            bottom: box.top + nav.clientTop + nav.clientHeight,
            right: box.left + nav.clientLeft + nav.clientWidth
          };
          const r = link.getBoundingClientRect();
          return {
            focusVisible: link.matches(":focus-visible"),
            ring: parseFloat(style.outlineWidth) + parseFloat(style.outlineOffset),
            room: { top: r.top - clip.top, bottom: clip.bottom - r.bottom, left: r.left - clip.left, right: clip.right - r.right }
          };
        })()
      JS
    end

    def scroll_last_entry_into_view
      page.evaluate_script(<<~JS)
        (() => {
          const nav = document.querySelector("#{BAR}");
          const links = nav.querySelectorAll("a");
          links[links.length - 1].scrollIntoView({ inline: "end", block: "nearest", behavior: "instant" });
          const box = nav.getBoundingClientRect();
          const r = links[links.length - 1].getBoundingClientRect();
          return { left: r.left, right: r.right, barLeft: box.left, barRight: box.right, scrollLeft: nav.scrollLeft };
        })()
      JS
    end
end
