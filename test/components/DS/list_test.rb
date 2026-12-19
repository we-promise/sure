require "test_helper"

class DS::ListTest < ViewComponent::TestCase
  test "wraps its rows in a bordered list split by hairlines" do
    render_inline(DS::List.new) { "<div class='row'>One</div><div class='row'>Two</div>".html_safe }

    assert_selector "div.rounded-lg.shadow-border-xs.bg-container.divide-y.divide-subdued > div.row", count: 2
    assert_no_selector "div.overflow-y-auto"
  end

  test "scrolls a long list inside a capped height" do
    render_inline(DS::List.new(scroll: true)) { "<div>One</div>".html_safe }

    assert_selector "div.divide-y.max-h-80.overflow-y-auto"
  end

  test "renders the element asked for and passes other options to it" do
    render_inline(DS::List.new(as: :ul, class: "mt-2", data: { testid: "rows" })) { "<li>One</li>".html_safe }

    assert_selector "ul.divide-y.mt-2[data-testid='rows'] > li", text: "One"
  end
end
