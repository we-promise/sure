require "application_system_test_case"

# Rows that put two controls side by side on a wide screen stack them on a
# phone, where half the width left an amount's input only a few pixels; from
# sm up they stay side by side as before.
class PhoneFormRowsTest < ApplicationSystemTestCase
  # Sized through WebDriver, so the tests run in any supported browser; a
  # phone width, under the sm breakpoint (640px) where the rows stack.
  PHONE = [ 390, 844 ].freeze
  WIDE = [ 1400, 900 ].freeze

  setup do
    @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false,
                  preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  teardown do
    reset_viewport
  end

  test "a goal's amount and date stack on a phone" do
    assert_rows(-> { visit new_goal_path }, "input[name='goal[target_amount]']", "input[name='goal[target_date]']")
  end

  test "a goal's funding account and its amount stack on a phone" do
    account = accounts(:depository)
    assert_rows(-> { visit new_goal_path },
                "label:has(#goal_account_ids_#{account.id})", "input[name='goal[allocations][#{account.id}]']")
  end

  test "a vehicle's year and mileage stack on a phone" do
    assert_rows(-> { visit edit_vehicle_path(accounts(:vehicle)) },
                "input[name='account[accountable_attributes][year]']",
                "input[name='account[accountable_attributes][mileage_value]']")
  end

  test "a classifier setting's text and number stack on a phone" do
    assert_rows(-> { visit settings_classifier_path },
                "p.text-sm", "input[name='bayes_settings[threshold]']", text: true)
  end

  # Each instance setting's control goes under its text on a phone and
  # beside it from sm up, measured in the browser rather than read off the
  # classes.
  test "instance setting rows stack their control under the text on a phone" do
    original_state = Setting.onboarding_state
    Setting.onboarding_state = "invite_only"
    with_self_hosting do
      sign_in users(:sure_support_staff)
      controls = %w[auto_sync_time market_data_sync_time page_cache_days page_cache_cooldown_minutes page_cache_max_mb
                    onboarding_state invite_only_default_family_id].map { |key| "[name='setting[#{key}]']" }

      page.current_window.resize_to(*PHONE)
      visit settings_hosting_path
      controls.each do |control|
        row = setting_row(control)
        assert_operator row[:control_top], :>=, row[:text_bottom] - 1, "#{control} sits under its text on a phone"
        assert_operator row[:control_width], :>=, row[:row_width] * 0.9, "#{control} takes the row's width on a phone"
      end

      page.current_window.resize_to(*WIDE)
      visit settings_hosting_path
      controls.each do |control|
        row = setting_row(control)
        assert_operator row[:control_top], :<, row[:text_bottom], "#{control} sits beside its text on a wide screen"
        assert_operator row[:control_left], :>=, row[:text_right], "#{control} sits right of its text on a wide screen"
        assert_operator row[:control_width], :<, row[:row_width] * 0.6, "#{control} keeps its own width on a wide screen"
      end
    end
  ensure
    Setting.onboarding_state = original_state
  end

  # The date sits beside the amount on a wide screen; an amount error under
  # the amount must not stretch the date's box, and on a phone the two stack.
  test "a goal's date keeps its height when the amount shows an error" do
    [ PHONE, WIDE ].each do |size|
      page.current_window.resize_to(*size)
      visit new_goal_path
      date = "input[name='goal[target_date]']"
      find(date, visible: :all)
      before = page.evaluate_script("document.querySelector(\"#{date}\").closest('.form-field').getBoundingClientRect().height")
      page.execute_script("document.querySelector(\"[data-goal-form-target='amountError']\").classList.remove('hidden')")
      assert_selector "[data-goal-form-target='amountError']", visible: true
      after = page.evaluate_script("document.querySelector(\"#{date}\").closest('.form-field').getBoundingClientRect().height")
      assert_in_delta before, after, 1, "the date's box keeps its height at #{size.join('x')}"
    end
  end

  private
    # Where a DS::SettingRow's text and control sit, for the control named.
    def setting_row(control)
      find(control, visible: :all)
      page.evaluate_script(<<~JS, control)
        ((control) => {
          const input = document.querySelector(control)
          let row = input.parentElement
          while (row && !(row.classList.contains("flex-col") && row.classList.contains("sm:flex-row"))) row = row.parentElement
          const text = row.firstElementChild.getBoundingClientRect()
          const field = input.getBoundingClientRect()
          const whole = row.getBoundingClientRect()
          return { text_bottom: text.bottom, text_right: text.right, control_top: field.top,
                   control_left: field.left, control_width: field.width, row_width: whole.width }
        })(arguments[0])
      JS
        .transform_keys(&:to_sym)
    end

    # Visits on a phone and on a wide screen and compares where the two
    # controls (their form fields) sit.
    def assert_rows(go, first, second, text: false)
      page.current_window.resize_to(*PHONE)
      go.call
      assert_operator page.evaluate_script("window.innerWidth"), :<, 640, "the phone viewport is under the sm breakpoint"
      phone = boxes(first, second, text:)
      assert_operator phone[:second_top], :>=, phone[:first_bottom] - 1, "#{second} should sit under #{first} on a phone"

      page.current_window.resize_to(*WIDE)
      go.call
      wide = boxes(first, second, text:)
      assert_operator wide[:second_top], :<, wide[:first_bottom], "#{second} should sit beside #{first} on a wide screen"
    end

    def boxes(first, second, text:)
      find(second, visible: :all, match: :first)
      page.evaluate_script(<<~JS, first, second, text)
        ((first, second, text) => {
          // The first element is looked up in the second's own row (the
          // nearest container that holds a match), not the first on the page.
          const secondElement = document.querySelector(second)
          let row = secondElement.parentElement
          while (row && !row.querySelector(first)) row = row.parentElement
          const box = (element, own) => (own ? element : (element.closest(".form-field") || element)).getBoundingClientRect()
          const a = box(row.querySelector(first), text)
          const b = box(secondElement, false)
          return { first_bottom: a.bottom, second_top: b.top }
        })(arguments[0], arguments[1], arguments[2])
      JS
        .transform_keys(&:to_sym)
    end
end
