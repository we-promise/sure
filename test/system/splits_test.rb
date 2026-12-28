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
        row.find("summary").click
        overflow = page.evaluate_script("arguments[0].scrollWidth - arguments[0].clientWidth", row)
        assert_operator overflow, :<=, 0, "split row content overflows its row by #{overflow}px"
      end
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
        find("summary").click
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
        find("summary").click
        assert_equal 1, picker_heights.uniq.size, "empty tag picker height differs: #{picker_heights}"

        find("[data-tag-select-target='button']").click
        find("[role='option'][data-tag-name='#{tags(:one).name}']").click
        find("[data-tag-select-target='selectionContainer']", text: tags(:one).name)

        assert_equal 1, picker_heights.uniq.size, "tag picker with a tag differs: #{picker_heights}"
      end
    end
  end

  test "leftover money fills the next row, adding one when needed" do
    bill = create_transaction(amount: 100, name: "Water", account: accounts(:depository))
    visit new_transaction_split_path(bill)

    within "dialog" do
      inputs = -> { all("[data-split-transaction-target='amountInput']") }

      inputs.call[0].send_keys "33"
      assert_selector "[data-split-transaction-target='amountInput']", count: 2
      assert_equal "67.00", inputs.call[1].value

      inputs.call[1].set "13"
      assert_selector "[data-split-transaction-target='amountInput']", count: 3
      assert_equal "54.00", inputs.call[2].value

      click_button I18n.t("splits.new.submit")
    end

    assert_text I18n.t("splits.create.success")
    assert_equal [ 33, 13, 54 ], bill.child_entries.in_split_order.map { |child| child.amount.to_i }
  end

  test "a split keeps at least two parts" do
    bill = create_transaction(amount: 100, name: "Water", account: accounts(:depository))
    visit new_transaction_split_path(bill)

    within "dialog" do
      remove = "button[aria-label='#{I18n.t("splits.new.remove_row")}']"
      assert_no_selector remove
      all("[data-split-transaction-target='amountInput']").first.fill_in with: "25"

      click_button I18n.t("splits.new.add_row")
      assert_selector remove, count: 3
      all(remove).last.click

      assert_no_selector remove
      assert_equal %w[25.00 75.00], amounts
    end
  end

  test "suggests a percentage rule after splitting" do
    bill = create_transaction(amount: 400, name: "PG&E", account: accounts(:depository))
    visit transactions_path
    # Open the dialog over the list, so saving returns there as it does for a user.
    execute_script("document.querySelector('turbo-frame#modal').src = arguments[0]", new_transaction_split_path(bill))

    within "dialog" do
      all("[data-split-transaction-target='amountInput']").first.fill_in with: "100"
      click_button I18n.t("splits.new.submit")
    end

    within("#cta") { click_link I18n.t("rules.category_rule_cta.create_rule") }

    within "dialog" do
      assert_equal %w[25.0 75.0], all("[data-rule--split-action-target='shareInput']").map(&:value)
    end
  end

  test "amounts take calculations and a new row takes the rest" do
    bill = create_transaction(amount: 400, name: "PG&E", account: accounts(:depository))
    visit new_transaction_split_path(bill)

    within "dialog" do
      all("[data-split-transaction-target='amountInput']").first.fill_in with: "400/5"
      assert_selector "[data-split-transaction-target='amountInput']", count: 2
      assert_equal "320.00", amounts.last
      assert_button I18n.t("splits.new.submit"), disabled: false

      all("[data-split-transaction-target='amountInput']").first.fill_in with: "100"
      assert_equal "300.00", amounts.last
      assert_button I18n.t("splits.new.submit"), disabled: false
    end
  end

  test "splits a bill by percentage" do
    bill = create_transaction(amount: 387.43, name: "PG&E", account: accounts(:depository))
    visit new_transaction_split_path(bill)

    within "dialog" do
      rows = all("[data-split-transaction-target='row']", count: 2)
      rows.last.find("[data-split-transaction-target='nameInput']").fill_in with: "Roommates"

      [ 25, 75 ].zip(rows).each do |share, row|
        row.find("[data-split-transaction-target='typeSelect']").select "%"
        row.find("[data-split-transaction-target='shareInput']").fill_in with: share
      end

      assert_text "= 96.86"
      assert_text "= 290.57"
      click_button I18n.t("splits.new.submit")
    end

    assert_text I18n.t("splits.create.success")
    assert_equal [ 96.86, 290.57 ], bill.child_entries.in_split_order.map { |child| child.amount.to_f }
  end

  test "amount rows offer no fill button once a row is a percentage" do
    bill = create_transaction(amount: 100, name: "Water", account: accounts(:depository))
    visit new_transaction_split_path(bill)

    within "dialog" do
      fill = "button[aria-label='#{I18n.t("splits.new.fill_remaining")}']"
      assert_selector fill, count: 2
      all("[data-split-transaction-target='typeSelect']").last.select "%"
      assert_selector fill, count: 1
    end
  end

  private
    def amounts
      all("[data-split-transaction-target='amountInput']").map(&:value)
    end

    # Heights of the category, merchant and tag fields in the current split row.
    def picker_heights
      evaluate_script(<<~JS, current_scope)
        Array.from(arguments[0].querySelectorAll(".category-select-container .form-field, .grid .form-field")).map((field) => Math.round(field.getBoundingClientRect().height))
      JS
    end
end
