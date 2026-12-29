require "application_system_test_case"

class SplitsTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @entry = create_transaction(amount: 100, name: "Split layout", account: accounts(:depository))
    @entry.split!([ { name: "Groceries", amount: 70 }, { name: "Household", amount: 30 } ])
  end

  test "edit dialog keeps each split row's category, merchant and tag pickers inside the row" do
    visit edit_transaction_split_path(@entry)

    within "dialog" do
      rows = all("[data-split-transaction-target='row']", minimum: 2)

      rows.each do |row|
        overflow = page.evaluate_script("arguments[0].scrollWidth - arguments[0].clientWidth", row)
        assert_operator overflow, :<=, 0, "split row content overflows its row by #{overflow}px"
      end
    end
  end

  # The name and amount line used to stop short of the lines below it: the
  # first row kept an empty spacer and the others an inline remove button
  # where the right edge should be. The remove button now sits on the card's
  # corner, so every line of every row ends at the same edge.
  test "new split rows line up the name and amount line with the pickers below" do
    entry = create_transaction(amount: 100, name: "Split widths", account: accounts(:depository))
    [ [ 1400, 900 ], [ 390, 844 ] ].each do |width, height|
      page.driver.browser.manage.window.resize_to(width, height)
      visit new_transaction_split_path(entry)

      within "dialog" do
        click_on I18n.t("splits.new.add_row")
        rows = all("[data-split-transaction-target='row']", count: 2)

        edges = rows.map do |row|
          page.evaluate_script(<<~JS, row)
            (function (card) {
              const right = (el) => Math.round(el.getBoundingClientRect().right)
              const amount = card.querySelector("[data-money-field-target='amount']").closest("[data-controller='money-field']")
              const tags = card.querySelector(".category-select-container").parentElement.lastElementChild
              return [right(amount), right(tags)]
            })(arguments[0])
          JS
        end
        edges.each { |amount_right, tags_right| assert_equal tags_right, amount_right, "at #{width}px" }
        assert_equal edges.first, edges.last, "rows differ at #{width}px"

        # The extra row can still be removed from its corner button.
        within(rows.last) { find("button[aria-label='#{I18n.t("splits.new.remove_row")}']").click }
        assert_selector "[data-split-transaction-target='row']", count: 1
      end
    end
  end

  test "a category too long for one line of the picker shows its full name" do
    long = @user.family.categories.create!(name: "Restaurants, takeaway, and delivery on weekdays", parent: categories(:food_and_drink))

    visit edit_transaction_split_path(@entry)

    within all(".category-select-container", minimum: 2).first do
      find("button[aria-haspopup='listbox']").click
      find("[data-select-target='menu'].opacity-100 input[type='search']").set("takeaway")
      option = find("[role='option'][data-value='#{long.id}']", text: long.display_name_with_parent)
      clipped = page.evaluate_script("[...arguments[0].querySelectorAll('span')].some((el) => el.scrollWidth > el.clientWidth && getComputedStyle(el).overflowX !== 'visible')", option)
      overflow = page.evaluate_script("arguments[0].scrollWidth - arguments[0].clientWidth", option)

      assert_not clipped, "the name is cut short"
      assert_operator overflow, :<=, 0, "the name runs past its row"
    end
  end

  test "edit dialog saves the merchant and tags picked with the DS pickers" do
    merchant = @user.family.merchants.create!(name: "Split Grocer")

    visit edit_transaction_split_path(@entry)

    within "dialog" do
      # child_entries has no ORDER BY, so find the named row instead of relying
      # on the database's row order.
      groceries_row = all("[data-split-transaction-target='row']", minimum: 2).to_a.find do |row|
        row.find("[data-split-transaction-target='nameInput']").value == "Groceries"
      end
      assert groceries_row, "expected a Groceries split row"

      within groceries_row do
        find("[data-merchant-select-target='button']").click
        find("[role='option'][data-merchant-name='#{merchant.name}']").click
        find("[data-tag-select-target='button']").click
        find("[role='option'][data-tag-name='#{tags(:one).name}']").click
      end

      click_button I18n.t("splits.edit.submit")
    end

    # The success notice dismisses itself. Check the saved row after Turbo redirects.
    assert_current_path transactions_path, wait: 20

    child = @entry.reload.child_entries.find_by!(name: "Groceries")
    assert_selector "##{dom_id(child)}", text: merchant.name
    assert_selector "##{dom_id(child)}", text: tags(:one).name
    assert_equal merchant.id, child.entryable.merchant_id
    assert_equal [ tags(:one).id ], child.entryable.tag_ids
  end

  test "tag picker in a split row stays as tall as the other pickers" do
    visit edit_transaction_split_path(@entry)

    within "dialog" do
      within all("[data-split-transaction-target='row']", minimum: 2).first do
        assert_equal 1, picker_heights.uniq.size, "empty tag picker height differs: #{picker_heights}"

        find("[data-tag-select-target='button']").click
        find("[role='option'][data-tag-name='#{tags(:one).name}']").click
        find("[data-tag-select-target='selectionContainer']", text: tags(:one).name)

        assert_equal 1, picker_heights.uniq.size, "tag picker with a tag differs: #{picker_heights}"
      end
    end
  end

  test "adding a split with the keyboard moves to its name" do
    visit edit_transaction_split_path(@entry)

    within "dialog" do
      find_button(I18n.t("splits.new.add_row")).send_keys(:enter)

      assert_selector "[data-split-transaction-target='row']", count: 3
      assert_selector "[data-split-transaction-target='row']:last-child [data-split-transaction-target='nameInput']:focus"
    end
  end

  private
    # Heights of the category, merchant and tag fields in the current split row.
    def picker_heights
      evaluate_script(<<~JS, current_scope)
        Array.from(arguments[0].querySelectorAll(".grid .form-field")).map((field) => Math.round(field.getBoundingClientRect().height))
      JS
    end
end
