require "test_helper"

class NavItemViewTest < ActionView::TestCase
  test "active nav item carries aria-current=\"page\"" do
    html = render(partial: "layouts/shared/nav_item", locals: {
      name: "Transactions",
      path: "/transactions",
      icon: "credit-card",
      icon_custom: false,
      active: true
    })

    assert_includes html, "aria-current=\"page\""
  end

  # Touch screens never trigger the hover background, so an inactive item
  # shows the same surface while the finger is down.
  test "inactive nav item darkens while pressed" do
    html = render(partial: "layouts/shared/nav_item", locals: {
      name: "Reports",
      path: "/reports",
      icon: "chart-bar",
      icon_custom: false,
      active: false
    })

    assert_includes html, "group-hover:bg-surface-hover"
    assert_includes html, "group-active:bg-surface-hover"
  end

  test "active nav item keeps its container surface while pressed" do
    html = render(partial: "layouts/shared/nav_item", locals: {
      name: "Reports",
      path: "/reports",
      icon: "chart-bar",
      icon_custom: false,
      active: true
    })

    assert_not_includes html, "group-active:"
  end

  test "inactive nav item omits aria-current" do
    html = render(partial: "layouts/shared/nav_item", locals: {
      name: "Transactions",
      path: "/transactions",
      icon: "credit-card",
      icon_custom: false,
      active: false
    })

    assert_not_includes html, "aria-current"
  end

  # The layout filters desktop-only items out of the bottom bar; the partial
  # itself accepts the flag and draws the same link with or without it.
  test "desktop_only defaults off and leaves the item's markup unchanged" do
    locals = { name: "Reports", path: "/reports", icon: "chart-bar", icon_custom: false, active: false }

    without_flag = render(partial: "layouts/shared/nav_item", locals: locals)

    assert_equal without_flag, render(partial: "layouts/shared/nav_item", locals: locals.merge(desktop_only: false))
    assert_equal without_flag, render(partial: "layouts/shared/nav_item", locals: locals.merge(desktop_only: true))
  end
end
