require "test_helper"

class HtmldocTest < ActionDispatch::IntegrationTest
  test "html and body apply a compilable --app-height utility with a 100dvh fallback" do
    get new_session_path
    assert_response :ok

    html_classes = css_select("html").first["class"].to_s.split
    body_classes = css_select("body").first["class"].to_s.split

    assert_includes html_classes, "h-[var(--app-height,100dvh)]"
    assert_includes body_classes, "h-[var(--app-height,100dvh)]"
    assert_not_includes body_classes, "h-[var(--app-height)]"
  end

  test "compiled tailwind stylesheet emits the --app-height 100dvh fallback utility" do
    tailwind_css = Rails.root.join("app/assets/builds/tailwind.css")
    skip "Tailwind stylesheet not built" unless tailwind_css.exist?

    css = tailwind_css.read
    assert_match(/\.h-\\\[var\\\(--app-height\\,100dvh\\\)\\\]/, css)
  end
end
