require "test_helper"

class DS::ExpandToggleTest < ViewComponent::TestCase
  test "renders the presence-marker attribute and icon-only shell the sidebar JS keys off" do
    render_inline(DS::ExpandToggle.new(
      expand_label: "Expand all",
      collapse_label: "Collapse all",
      data: { account_sidebar_expand_all: true },
      class_name: "shrink-0"
    ))

    # `true` (not nil) is required: the tag helper drops nil-valued data keys,
    # which would omit the attribute and break the [data-...] selector.
    assert_selector "button[data-account-sidebar-expand-all]"
    assert_selector "button[data-account-sidebar-expand-all][type='button']"
    assert_selector "button[data-expand-label='Expand all']"
    assert_selector "button[data-collapse-label='Collapse all']"
    assert_selector "button[aria-expanded='false']"
    # Icon-only: the accessible name lives on the button (not a text node), and
    # both state icons are present (the collapse icon is hidden by default and
    # revealed by JS once the groups are all open).
    assert_selector "button[aria-label='Expand all']"
    assert_selector "button [data-icon='expand']"
    assert_selector "button [data-icon='collapse']", visible: :all
  end

  test "renders the balance-sheet marker without a shrink class" do
    render_inline(DS::ExpandToggle.new(
      expand_label: "Expand all",
      collapse_label: "Collapse all",
      data: { balance_sheet_expand_all: true }
    ))

    assert_selector "button[data-balance-sheet-expand-all]"
    assert_selector "button[data-balance-sheet-expand-all][aria-expanded='false']"
    assert_selector "button[aria-label='Expand all']"
    assert_selector "button [data-icon='expand']"
    assert_selector "button [data-icon='collapse']", visible: :all
  end

  test "keeps the shared icon-only outline style and the caller's extra class" do
    render_inline(DS::ExpandToggle.new(
      expand_label: "Expand all",
      collapse_label: "Collapse all",
      data: { account_sidebar_expand_all: true },
      class_name: "shrink-0"
    ))

    assert_selector "button.shrink-0.border.border-primary.bg-container.text-primary"
    assert_no_selector "button[hidden]", visible: :all
  end

  test "ghost variant is borderless and can start hidden" do
    render_inline(DS::ExpandToggle.new(
      expand_label: "Show all labels",
      collapse_label: "Compact labels",
      data: { action: "click->cashflow-expand#toggleLabelMode" },
      variant: :ghost,
      hidden: true
    ))

    assert_selector "button.w-6.h-6.text-secondary[hidden][data-action]", visible: :all
    assert_no_selector "button.border", visible: :all
  end

  test "rejects an unknown variant" do
    assert_raises(ArgumentError) do
      DS::ExpandToggle.new(expand_label: "Expand", collapse_label: "Collapse", data: {}, variant: :unknown)
    end
  end
end
