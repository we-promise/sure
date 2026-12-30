require "application_system_test_case"

class FloatingPanelsPhoneTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    @account = accounts(:depository)
  end

  teardown { page.current_window.resize_to(1400, 1400) }

  # A panel taller than the room above and below its row opened above it and
  # ran past the top of the screen, search box first.
  test "the category picker stays on a phone's screen wherever its row is" do
    [ [ 390, 844 ], [ 360, 780 ] ].each do |size|
      page.current_window.resize_to(*size)
      %w[start center end].each do |block|
        picker = open_category_picker(block)
        assert_on_screen picker.find("[data-DS--popover-target=content]"), "row at the #{block}, #{size.join(" x ")}"
      end
    end
  end

  # Kept on the screen at any cost, the panel would stay there after its row
  # had scrolled away.
  test "an open category picker scrolls away with its row" do
    page.current_window.resize_to(360, 780)
    picker = open_category_picker("center")
    assert_on_screen picker.find("[data-DS--popover-target=content]"), "before scrolling"

    page.execute_script("document.querySelector('main').scrollTo({ top: 0, behavior: 'instant' })")

    page.document.synchronize(5) do
      row_top, panel_top, panel_bottom = picker.evaluate_script(<<~JS)
        (() => {
          const box = (target) => this.querySelector(`[data-DS--popover-target=${target}]`).getBoundingClientRect();
          return [box("button").top, box("content").top, box("content").bottom];
        })()
      JS
      raise Capybara::ExpectationNotMet, "the row is still on the screen at #{row_top}" unless row_top > page.evaluate_script("window.innerHeight")
      raise Capybara::ExpectationNotMet, "the panel (#{panel_top} to #{panel_bottom}) left its row at #{row_top}" unless panel_bottom >= row_top - 20
    end
  end

  # Menus share the picker's positioning; none is this tall today, so the test
  # makes one.
  test "a tall menu stays on a phone's screen" do
    page.current_window.resize_to(360, 780)
    visit categories_path
    menu = find("[data-controller='DS--menu']", match: :first)
    menu.evaluate_script("this.scrollIntoView({ block: 'center', behavior: 'instant' })")
    panel = menu.find("[data-DS--menu-target=content]", visible: :all)
    panel.evaluate_script("this.firstElementChild.style.minHeight = '500px'")
    menu.find("[data-DS--menu-target=button]").evaluate_script("this.click()")

    assert_on_screen menu.find("[data-DS--menu-target=content]"), "menu"
  end

  # Neither side of the balance has room for the text, so the bubble opened to
  # the left and ran off the screen.
  test "a balance tooltip stays on a phone's screen" do
    create_transaction(account: @account, name: "Coffee", date: Date.current)

    [ [ 390, 844 ], [ 360, 780 ] ].each do |size|
      page.current_window.resize_to(*size)
      visit account_path(@account, tab: "activity")
      trigger = find("[data-controller='DS--tooltip'][data-DS--tooltip-placement-value=left]", match: :first)
      trigger.evaluate_script("this.scrollIntoView({ block: 'center', behavior: 'instant' })")
      trigger.hover

      assert_on_screen trigger.find("[data-DS--tooltip-target=tooltip]"), size.join(" x ")
    end
  end

  # Room beside the icon is not a reason to leave the top: the bubble only has
  # to slide along to fit.
  test "a tooltip near the edge of a wide screen stays above its trigger" do
    visit account_path(@account, tab: "activity")
    trigger = find("[data-controller='DS--tooltip'][data-DS--tooltip-placement-value=top]", match: :first)
    page.execute_script(<<~JS, trigger)
      Object.assign(arguments[0].style, { position: "fixed", top: "300px", right: "20px", zIndex: 100 });
      arguments[0].querySelector("[data-DS--tooltip-target=tooltip]").style.width = "300px";
    JS
    trigger.hover

    bubble = trigger.find("[data-DS--tooltip-target=tooltip]")
    assert_on_screen bubble, "bubble"
    assert_operator bubble.evaluate_script("this.getBoundingClientRect().bottom"), :<=, 300
  end

  private
    def open_category_picker(block)
      @entries ||= begin
        15.times { |i| @user.family.categories.create!(name: "Category #{i}", color: "#e99537", lucide_icon: "drama") }
        12.times.map { |i| create_transaction(account: @account, name: "Coffee #{i}", date: i.days.ago.to_date) }
      end
      visit transactions_path
      row = find("turbo-frame##{dom_id(@entries[6])}")
      row.evaluate_script("this.scrollIntoView({ block: #{block.to_json}, behavior: 'instant' })")
      picker = row.find("[data-DS--popover-frame-id-value=category_dropdown]", match: :first)
      picker.find("[data-DS--popover-target=button]").evaluate_script("this.click()")
      # Any visibility: off the screen is what the tests look for.
      picker.assert_selector("turbo-frame#category_dropdown input[type=search]", visible: :all)
      picker
    end

    # Positions settle a frame or two after the panel shows or its content loads.
    def assert_on_screen(panel, message)
      page.document.synchronize(5) do
        box = panel.evaluate_script("(({ top, left, right, bottom }) => ({ top, left, right, bottom }))(this.getBoundingClientRect())")
        width, height = page.evaluate_script("[window.innerWidth, window.innerHeight]")
        fits = box["top"] >= 0 && box["left"] >= 0 && box["right"] <= width && box["bottom"] <= height
        raise Capybara::ExpectationNotMet, "#{message}: #{box.transform_values(&:round)} is off a #{width} x #{height} screen" unless fits
        assert fits
      end
    end
end
