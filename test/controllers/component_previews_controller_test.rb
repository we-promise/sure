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

  test "converts numeric query parameters for progress previews" do
    get "/design-system/preview/progress_ring_component/default", params: { size: "48", percent: "25", stroke_width: "4" }
    assert_response :success
    assert_select "svg[width='48.0']"
    assert_select "body", text: /25%/
  end

  test "false query parameters do not enable boolean preview options" do
    get "/design-system/preview/pill_component/default", params: { dot_only: "false", label: "Visible label" }
    assert_response :success
    assert_select "body", text: /Visible label/

    get "/design-system/preview/button_component/default", params: { disabled: "false" }
    assert_response :success
    assert_select "button[disabled]", count: 0
  end

  test "rejects invalid numeric preview parameters" do
    get "/design-system/preview/progress_ring_component/default", params: { size: "not-a-number" }
    assert_response :bad_request
  end

  test "renders a component preview in the component preview layout" do
    get "/design-system/preview/detail_row_component/default"

    assert_response :success
    assert_select "title", "Component Preview"
    assert_select "body", text: /TARGET 00023 SAN MATEO CA/
  end
end
