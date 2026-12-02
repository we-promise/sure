require "application_system_test_case"

# Rows that put two controls side by side on a wide screen stack them on a
# phone, where half the width left an amount's input only a few pixels; from
# sm up they stay side by side as before.
class PhoneFormRowsTest < ApplicationSystemTestCase
  # Chrome will not shrink a window below ~500px, so the phone is emulated.
  PHONE = [ 390, 844 ].freeze

  setup do
    @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false,
                  preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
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
                "p:has(+ p):is(.text-sm)", "input[name='bayes_settings[threshold]']", text: true)
  end

  private
    # Visits on a phone and on a wide screen and compares where the two
    # controls (their form fields) sit.
    def assert_rows(go, first, second, text: false)
      emulate_phone
      go.call
      phone = boxes(first, second, text:)
      assert_operator phone[:second_top], :>=, phone[:first_bottom] - 1, "#{second} should sit under #{first} on a phone"

      page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
      page.driver.browser.manage.window.resize_to(1400, 900)
      go.call
      wide = boxes(first, second, text:)
      assert_operator wide[:second_top], :<, wide[:first_bottom], "#{second} should sit beside #{first} on a wide screen"
    end

    def emulate_phone
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: PHONE[0], height: PHONE[1], deviceScaleFactor: 1, mobile: true)
    end

    def boxes(first, second, text:)
      find(second, visible: :all, match: :first)
      page.evaluate_script(<<~JS, first, second, text)
        ((first, second, text) => {
          const box = (selector, own) => {
            const element = document.querySelector(selector)
            const target = own ? element : (element.closest(".form-field") || element)
            return target.getBoundingClientRect()
          }
          const a = box(first, text)
          const b = box(second, false)
          return { first_bottom: a.bottom, second_top: b.top }
        })(arguments[0], arguments[1], arguments[2])
      JS
        .transform_keys(&:to_sym)
    end
end
