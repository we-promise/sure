require "application_system_test_case"

class PickerRowsTest < ApplicationSystemTestCase
  setup do
    sign_in users(:family_admin)
    visit new_transaction_url
  end

  test "rows stay in place when an account is picked" do
    assert_rows_stay_in_place(
      picker: "[data-controller~='select']:has([data-transaction-form-target='account'])",
      option: "[role='option'][data-value='#{accounts(:depository).id}']"
    )
  end

  test "rows stay in place when a merchant is picked" do
    find("summary", text: /details/i).click

    assert_rows_stay_in_place(
      picker: "[data-controller='merchant-select']",
      option: "[data-merchant-id='#{merchants(:netflix).id}']"
    )
  end

  test "rows stay in place when a tag is picked" do
    find("summary", text: /details/i).click

    assert_rows_stay_in_place(
      picker: "[data-controller='tag-select']",
      option: "[data-tag-id='#{tags(:one).id}']"
    )
  end

  test "only the account picked last is checked" do
    within "[data-controller~='select']:has([data-transaction-form-target='account'])" do
      [ accounts(:depository), accounts(:credit_card), accounts(:depository) ].each do |account|
        find("button[aria-haspopup='listbox']").click
        find("[role='option'][data-value='#{account.id}']").click
        assert_selector "button[aria-expanded='false']"

        find("button[aria-haspopup='listbox']").click
        assert_selector "[role='option'][data-value='#{account.id}'] .check-icon"
        assert_selector ".check-icon", count: 1
        find("button[aria-haspopup='listbox']").click
        assert_selector "button[aria-expanded='false']"
      end
    end
  end

  private
    # Picks an unselected option, reopens the menu if picking closed it, and
    # compares where every row's content starts before and after.
    def assert_rows_stay_in_place(picker:, option:)
      within picker do
        find("button[aria-haspopup='listbox']").click
        assert_no_selector "#{option} .check-icon"
        before = content_offsets(picker)

        find(option).click
        trigger = find("button[aria-haspopup='listbox']")
        trigger.click if trigger["aria-expanded"] == "false"
        assert_selector "#{option} .check-icon"

        assert_operator before.size, :>, 1
        assert_equal before, content_offsets(picker)
      end
    end

    # The distance from each row's left edge to the first thing after its check mark.
    def content_offsets(picker)
      page.evaluate_script(<<~JS, picker)
        ((picker) => [...document.querySelectorAll(`${picker} [role='option']`)].map((row) => {
          const content = document.createRange()
          content.setStartAfter(row.querySelector(".check-icon"))
          content.setEndAfter(row.lastChild)
          return Math.round(content.getBoundingClientRect().left - row.getBoundingClientRect().left)
        }))(arguments[0])
      JS
    end
end
