require "test_helper"

class WizardTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(set_onboarding_preferences_at: nil)
    sign_in @user
  end

  test "wizard layout constrains viewport height and keeps main scrollable with footer" do
    get tools_onboarding_url
    assert_response :ok

    wrapper = css_select("body > div.flex.flex-col").first
    assert_not_nil wrapper
    wrapper_classes = wrapper["class"].to_s.split
    assert_includes wrapper_classes, "h-[var(--app-height,100dvh)]"
    assert_includes wrapper_classes, "overflow-hidden"

    header_classes = css_select("body > div > header").first["class"].to_s.split
    assert_includes header_classes, "shrink-0"

    main_classes = css_select("body > div > main").first["class"].to_s.split
    assert_includes main_classes, "grow"
    assert_includes main_classes, "min-h-0"
    assert_includes main_classes, "overflow-y-auto"
    assert_includes main_classes, "overscroll-contain"
    assert_includes main_classes, "[-webkit-overflow-scrolling:touch]"

    assert_select "body > div > div.shrink-0 > footer", count: 1
  end

  test "compiled tailwind stylesheet includes wizard layout scroll and height utilities" do
    tailwind_css = Rails.root.join("app/assets/builds/tailwind.css")
    skip "Tailwind stylesheet not built" unless tailwind_css.exist?

    css = tailwind_css.read
    skip "Tailwind stylesheet is a test placeholder" if css.strip == "/* test */"

    assert_includes css, ".h-\\[var\\(--app-height\\,100dvh\\)\\]"
    assert_includes css, ".min-h-0"
    assert_includes css, ".overscroll-contain"
  end
end
