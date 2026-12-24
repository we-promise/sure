require "test_helper"

class ComponentPreviewsControllerTest < ActionDispatch::IntegrationTest
  test "redirects the design system to the native preview index" do
    get "/design-system"
    assert_redirected_to "/design-system/preview"
    follow_redirect!
    assert_response :success
    assert_select "a[href='/design-system/preview/detail_row_component/default']"
  end

  test "renders an alert preview without Lookbook" do
    get "/design-system/preview/alert_component/default", params: { message: "Preview alert", theme: "dark" }
    assert_response :success
    assert_select "html[data-theme='dark']"
    assert_select "body", text: /Preview alert/
  end

  test "renders a component preview in the component preview layout" do
    get "/design-system/preview/detail_row_component/default"

    assert_response :success
    assert_select "title", "Component Preview"
    assert_select "body", text: /TARGET 00023 SAN MATEO CA/
  end
end
