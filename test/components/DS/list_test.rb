require "test_helper"

class DS::ListTest < ViewComponent::TestCase
  test "renders a bordered, divided list around its rows" do
    render_inline(DS::List.new) { "<li>One</li><li>Two</li>".html_safe }

    assert_selector "ul.divide-y.border.rounded-lg li", count: 2
  end

  test "an ordered list is an ol, and options go on the tag" do
    render_inline(DS::List.new(ordered: true, id: "routes", class: "mt-2")) { "<li>One</li>".html_safe }

    assert_selector "ol#routes.mt-2.divide-y li", text: "One"
  end
end
