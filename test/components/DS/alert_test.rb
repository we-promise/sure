require "test_helper"

class DS::AlertTest < ViewComponent::TestCase
  test "renders a boxed alert by default" do
    render_inline(DS::Alert.new(message: "Heads up", variant: :warning))

    alert = page.find("div.p-4")
    assert_includes alert[:class], "bg-warning/10"
    assert_includes alert[:class], "border"
    assert_text "Heads up"
  end

  test "compact renders one line of variant-colored text without the box" do
    render_inline(DS::Alert.new(message: "Last sync completed with errors", variant: :warning, compact: true))

    alert = page.find("div.text-warning")
    assert_includes alert[:class], "flex"
    refute_includes alert[:class], "p-4"
    refute_includes alert[:class], "bg-warning/10"
    refute_includes alert[:class], "border"
    assert_selector "div.text-warning svg"
    assert_selector "div.text-warning .sr-only", text: "#{I18n.t('ds.alert.variants.warning')}:"
    assert_text "Last sync completed with errors"
  end

  test "compact colors the line after its variant" do
    { info: "text-info", success: "text-success", error: "text-destructive", destructive: "text-destructive" }.each do |variant, text_class|
      render_inline(DS::Alert.new(message: "x", variant: variant, compact: true))

      assert_selector "div.#{text_class}", text: "x"
    end
  end

  test "compact leads with the title and keeps the live role" do
    render_inline(DS::Alert.new(title: "Reconnect", message: "Credentials expired", variant: :error, live: :alert, compact: true))

    assert_selector "div[role='alert'] .font-medium", text: "Reconnect"
    assert_text "Credentials expired"
  end

  test "compact renders block content in place of the message" do
    render_inline(DS::Alert.new(variant: :info, compact: true)) { "Slot text" }

    assert_selector "div.text-info", text: "Slot text"
  end
end
