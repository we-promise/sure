require "application_system_test_case"
class ZzP3Test < ApplicationSystemTestCase
  DIR = "/workspace/Sure/shots-p3"
  def device(mode)
    b = page.driver.browser
    if mode == "phone"
      b.execute_cdp("Emulation.setDeviceMetricsOverride", width: 390, height: 844, deviceScaleFactor: 2, mobile: true)
      b.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 5)
    else
      b.execute_cdp("Emulation.clearDeviceMetricsOverride")
      b.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false, maxTouchPoints: 1)
      b.manage.window.resize_to(1400, 900)
    end
  end
  def shot(name, mode, target, &go)
    go.call; sleep 0.9
    page.execute_script("document.querySelector(arguments[0])?.scrollIntoView({block: 'center'})", target)
    sleep 0.3
    page.save_screenshot("#{DIR}/#{ENV['TAG']}-#{name}-#{mode}.png")
    puts "SHOT #{name} #{mode} #{page.evaluate_script('!!document.querySelector(arguments[0])', target)}"
  rescue => e
    puts "FAIL #{name} #{mode}: #{e.message[0, 160]}"
  end
  test "p3" do
    user = ENV["CACHE"] ? users(:sure_support_staff) : users(:family_admin)
    user.update!(show_sidebar: false, show_ai_sidebar: false, preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in user
    Security.stubs(:provider).returns(nil); Security.stubs(:providers).returns([])
    %w[desktop phone].each do |mode|
      device(mode)
      unless ENV["CACHE"]
      shot("01-vehicle-edit", mode, "input[name$='[year]']") { visit edit_vehicle_path(accounts(:vehicle)) }
      shot("02-vehicle-new", mode, "input[name$='[year]']") { visit new_vehicle_path }
      shot("03-goal-new-amount", mode, "input[name$='[target_amount]']") { visit new_goal_path }
      shot("04-goal-new-funding", mode, "label.cursor-pointer input[type=checkbox]") { visit new_goal_path }
      shot("05-classifier", mode, "input[name='bayes_settings[threshold]']") { visit settings_classifier_path }
      shot("06-classifier-options", mode, "input[name='bayes_settings[self_label_grace_days]']") { visit settings_classifier_path; page.execute_script("document.querySelectorAll('details').forEach(d => d.open = true)") }
      end
      with_self_hosting { shot("07-hosting-page-cache", mode, "input[name*='page_cache_days']") { visit settings_hosting_path } }
    end
  end
end
