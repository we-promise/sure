require "test_helper"

class SettingsNavItemViewTest < ActionView::TestCase
  # On a phone the settings nav is a horizontal strip of these items, and
  # touch screens never trigger the hover background.
  test "inactive settings nav item darkens while pressed" do
    view.stubs(:page_active?).returns(false)

    html = render(partial: "settings/settings_nav_item", locals: { name: "Profile", path: "/settings/profile", icon: "circle-user" })

    assert_includes html, "hover:bg-surface-hover"
    assert_includes html, "active:bg-surface-hover"
  end

  test "current settings nav item keeps its container surface while pressed" do
    view.stubs(:page_active?).returns(true)

    html = render(partial: "settings/settings_nav_item", locals: { name: "Profile", path: "/settings/profile", icon: "circle-user" })

    assert_includes html, "bg-container"
    assert_not_includes html, "active:"
  end
end
