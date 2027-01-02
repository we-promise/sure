require "application_system_test_case"

class Settings::PreferencesTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.family.update!(timezone: "America/New_York")
  end

  test "finds a time zone by its identifier, saves it and keeps it after reload" do
    visit settings_preferences_path

    trigger = find("button#timezone_trigger")
    container = trigger.ancestor("div.relative", match: :first)
    trigger.click
    container.find("input[type='search']", visible: true).set("Asia/Ho_Chi")
    container.find("[role='listbox'] [role='option'][data-value='Asia/Ho_Chi_Minh']", visible: true).click

    assert_text "(+07:00) Asia/Ho Chi Minh"
    # The form auto-submits; wait for the save before reloading the page.
    page.document.synchronize do
      raise Capybara::ExpectationNotMet unless @user.family.reload.timezone == "Asia/Ho_Chi_Minh"
    end

    visit settings_preferences_path
    assert_selector "button#timezone_trigger", text: "(+07:00) Asia/Ho Chi Minh"
  end

  test "Enter picks the country typed, not an earlier one that only contains its name" do
    visit settings_preferences_path

    trigger = find("button#country_trigger")
    trigger.click
    search = trigger.ancestor("div.relative", match: :first).find("[data-select-target='menu'].opacity-100 input[type='search']")
    search.set("guinea")
    search.send_keys(:enter)

    assert_selector "button#country_trigger", text: /\A\S+ Guinea\z/
  end

  test "going back to the country's investment types drops a toggle not saved yet" do
    @user.family.update!(investment_subtype_regions: %w[fr])
    visit settings_preferences_path

    # In one script, so the click always comes before the autosave is due. The
    # save is held up on the server until well after that.
    slow_down_user_updates(1.5) do
      toggle_region_and_reset
      assert_followed_country
    end

    assert_nil @user.family.reload.investment_subtype_regions
  end

  test "going back to the country's investment types waits for a save already sent" do
    @user.family.update!(investment_subtype_regions: %w[fr])
    visit settings_preferences_path

    # The autosave leaves after 500 ms and the server holds only it, so a
    # reset sent meanwhile would be overwritten by it.
    slow_down_user_updates(2, only_first: true) do
      toggle_region_and_reset(delay: 1000)
      assert_followed_country
    end

    assert_nil @user.family.reload.investment_subtype_regions
  end

  test "a country turned on while another one is being saved is kept" do
    @user.family.update!(investment_subtype_regions: %w[us])
    visit settings_preferences_path

    # The second switch is flipped while the server holds the first save. In one
    # case that save ends before the second is due, in the other after it.
    [ [ 0.6, %w[fr de] ], [ 2.5, %w[se ch] ] ].each do |delay, regions|
      slow_down_user_updates(delay, only_first: true) do
        toggle_regions(*regions, delay: 1000)
        page.document.synchronize(10) do
          raise Capybara::ExpectationNotMet unless (regions - @user.family.reload.investment_subtype_regions).empty?
        end
      end
      regions.each { |region| assert_selector "#investment_subtype_region_#{region}:checked", visible: :all }
    end

    assert_equal %w[us fr de ch se], @user.family.reload.investment_subtype_regions
  end

  private
    def toggle_regions(first, second, delay:)
      execute_script(<<~JS, first, second, delay)
        const [first, second, delay] = arguments;
        const toggle = (region) => document.getElementById(`investment_subtype_region_${region}`).click();
        toggle(first);
        setTimeout(() => toggle(second), delay);
      JS
    end

    def toggle_region_and_reset(delay: 0)
      execute_script(<<~JS, I18n.t("settings.preferences.show.investment_subtypes_follow_country"), delay)
        const [label, delay] = arguments;
        const reset = [...document.querySelectorAll("button")].find((button) => button.textContent.includes(label));
        document.getElementById("investment_subtype_region_se").click();
        if (delay) { setTimeout(() => reset.click(), delay) } else { reset.click() }
      JS
    end

    # The page offers the reset only while the family has its own selection.
    # The button is disabled while its form is being sent, so count that too.
    def assert_followed_country
      assert_no_button I18n.t("settings.preferences.show.investment_subtypes_follow_country"), disabled: :all, wait: 10
    end

    # The app runs in this process, so its updates of the user can be held up.
    # Returns once every update that started is done.
    def slow_down_user_updates(seconds, only_first: false)
      calls = Concurrent::AtomicFixnum.new
      running = Concurrent::AtomicFixnum.new
      update = User.instance_method(:update)
      User.define_method(:update) do |*args|
        running.increment
        sleep seconds if calls.increment == 1 || !only_first
        update.bind_call(self, *args)
      ensure
        running.decrement
      end
      yield
      sleep 0.1 until running.value.zero?
    ensure
      User.remove_method(:update)
    end
end
