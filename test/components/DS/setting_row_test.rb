require "test_helper"

class DS::SettingRowTest < ViewComponent::TestCase
  test "renders the label, hint and the caller's switch" do
    render_inline(DS::SettingRow.new(label: "Recurring transactions", hint: "Detect repeating payments")) do |row|
      "<input type='checkbox' role='switch' aria-labelledby='#{row.label_id}' aria-describedby='#{row.hint_id}'>".html_safe
    end

    assert_selector "div.flex.justify-between p.text-sm.text-primary", text: "Recurring transactions"
    assert_selector "p.text-xs.text-secondary", text: "Detect repeating payments"
    label_id = page.find("p.text-primary")[:id]
    assert label_id.present?
    assert_selector "input[role=switch][aria-labelledby='#{label_id}']"
    hint_id = page.find("p.text-xs")[:id]
    assert hint_id.present?
    assert_selector "input[role=switch][aria-describedby='#{hint_id}']"
  end

  test "omits the hint when none is given" do
    row = DS::SettingRow.new(label: "Include in finances")
    render_inline(row) { "" }

    assert_selector "p", count: 1
    assert_nil row.hint_id
  end

  test "takes a link or button as its control" do
    render_inline(DS::SettingRow.new(label: "Managed elsewhere", hint: "Change it from its source")) do
      "<a href='/source'>Open</a>".html_safe
    end

    assert_selector "div.flex.justify-between a[href='/source']", text: "Open"
  end

  test "uses a given label id and merges the caller's class" do
    render_inline(DS::SettingRow.new(label: "Include in finances", label_id: "finances_label", class: "py-2")) { "" }

    assert_selector "div.flex.py-2 p#finances_label", text: "Include in finances"
  end

  test "given its control's id, the label works the switch, and the tip stays outside it" do
    render_inline(DS::SettingRow.new(label: "Use chat's models", info: "Same as chat", about: "Use chat's models for Bills", control_id: "follow")) { "" }

    assert_selector "label[for=follow]", text: "Use chat's models"
    assert_no_selector "label button"
    assert_selector "button[aria-label=\"About Use chat's models for Bills\"]"
  end
end
