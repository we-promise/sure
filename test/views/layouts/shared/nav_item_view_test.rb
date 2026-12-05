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

  # The layout reads the key to drop entries the user hid from the bottom
  # bar; the partial accepts it and draws the same link.
  test "key leaves the item's markup unchanged" do
    locals = { name: "Reports", path: "/reports", icon: "chart-bar", icon_custom: false, active: false }

    assert_equal render(partial: "layouts/shared/nav_item", locals: locals),
                 render(partial: "layouts/shared/nav_item", locals: locals.merge(key: "reports"))
  end
end
