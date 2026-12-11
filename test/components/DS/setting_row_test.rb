require "test_helper"

class DS::SettingRowTest < ViewComponent::TestCase
  test "renders the label, hint and the caller's switch" do
    render_inline(DS::SettingRow.new(label: "Settle at maturity", hint: "Pays the bond out when it matures")) do |row|
      "<input type='checkbox' role='switch' aria-labelledby='#{row.label_id}' aria-describedby='#{row.hint_id}'>".html_safe
    end

    assert_selector "div.flex.justify-between p.text-sm.text-primary", text: "Settle at maturity"
    assert_selector "p.text-xs.text-secondary", text: "Pays the bond out when it matures"
    label_id = page.find("p.text-primary")[:id]
    assert label_id.present?
    assert_selector "input[role=switch][aria-labelledby='#{label_id}']"
    hint_id = page.find("p.text-xs")[:id]
    assert hint_id.present?
    assert_selector "input[role=switch][aria-describedby='#{hint_id}']"
  end

  test "omits the hint when none is given" do
    row = DS::SettingRow.new(label: "Auto-buy")
    render_inline(row) { "" }

    assert_selector "p", count: 1
    assert_nil row.hint_id
  end

  test "takes a link or button as its control" do
    render_inline(DS::SettingRow.new(label: "Managed by its bond", hint: "Change it from the bond")) do
      "<a href='/bond'>View bond</a>".html_safe
    end

    assert_selector "div.flex.justify-between a[href='/bond']", text: "View bond"
  end

  test "uses a given label id and merges the caller's class" do
    render_inline(DS::SettingRow.new(label: "Auto-buy", label_id: "auto_buy_label", class: "py-2")) { "" }

    assert_selector "div.flex.py-2 p#auto_buy_label", text: "Auto-buy"
  end
end
