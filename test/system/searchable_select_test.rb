require "application_system_test_case"

class SearchableSelectTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in users(:family_admin)
    @entry = create_transaction(amount: 100, name: "Search and pick", account: accounts(:depository))
    @entry.split!([ { name: "Only part", amount: 100 } ])
    visit edit_transaction_split_path(@entry)
  end

  test "typing on the field searches, whether the list is open or closed" do
    within category_picker do
      trigger.click
      assert_selector "button[aria-expanded='true']"
      trigger.send_keys("rest")
      assert_searching_for "rest"

      find("input[type='search']").send_keys(:escape)
      assert_selector "button[aria-expanded='false']:focus"
      trigger.send_keys("inc")
      assert_searching_for "inc"
    end
  end

  test "typing on a field without a search box leaves its list closed" do
    visit new_transactions_bulk_update_url

    within "[data-controller~='select']:has(#merchant_id_trigger)" do
      # Focusing the field from a script would open the list by itself.
      trigger.click
      assert_selector "button[aria-expanded='true']"
      trigger.click
      assert_selector "button[aria-expanded='false']:focus"

      trigger.send_keys("a")
      assert_equal "false", trigger["aria-expanded"]
    end
  end

  test "Enter in the search box picks the highlighted top match and leaves the form open" do
    within category_picker do
      search = open_list

      search.send_keys(:enter)
      assert_no_selector HIGHLIGHTED

      search.send_keys("no such category", :enter)
      assert_no_selector "[role='option']"
      assert_selector "button[aria-expanded='true']"

      search.set("rest")
      assert_selector HIGHLIGHTED, count: 1, text: "Restaurants"
      search.send_keys(:enter)

      assert_selector "button[aria-expanded='false']", text: "Restaurants"
    end

    click_button I18n.t("splits.edit.submit")
    assert_text I18n.t("splits.update.success")
    assert_equal categories(:subcategory), @entry.reload.child_entries.sole.entryable.category
  end

  test "Enter picks an exact name over an earlier row that only contains it" do
    family = users(:family_admin).family
    [ "Bank income", "2026 Taxes", "Taxes", "🇫🇷 Travel", "Travel" ].each { |name| family.categories.create!(name: name) }
    [ "Fast restaurants", "401k" ].each { |name| family.categories.create!(name: name, parent: categories(:food_and_drink)) }
    visit edit_transaction_split_path(@entry)

    within category_picker do
      { "income" => "Income",
        "taxes" => "Taxes",
        "travel" => "Travel",
        "k" => "Bank income",
        "restaurants" => "Food & Drink > Restaurants",
        "food & drink > restaurants" => "Food & Drink > Restaurants",
        "restaurant" => "Food & Drink > Fast restaurants" }.each do |query, picked|
        search = open_list
        search.set(query)
        assert_selector HIGHLIGHTED, count: 1, exact_text: picked
        search.send_keys(:enter)

        assert_selector "button[aria-expanded='false']", exact_text: picked
      end
    end
  end

  test "a subcategory row names its parent only while a search hides the parent's row" do
    within category_picker do
      search = open_list
      row = find("[role='option'][data-value='#{categories(:subcategory).id}']")
      assert_equal "Restaurants", row.text

      search.set("rest")
      assert_no_selector "[role='option']", exact_text: "Food & Drink"
      assert_equal "Food & Drink > Restaurants", row.text

      search.set("food")
      assert_selector "[role='option']", exact_text: "Food & Drink"
      assert_equal "Restaurants", row.text

      row.click
      assert_equal "Food & Drink > Restaurants", trigger.text
    end
  end

  test "a subcategory row names its parent when the parent isn't in the list" do
    visit new_category_deletion_url(categories(:food_and_drink))

    find("#replacement_category_id_trigger").click

    assert_equal "Food & Drink > Restaurants", find("[role='option'][data-value='#{categories(:subcategory).id}']").text
  end

  test "Enter finds a name typed without its accents, unless another name is spelled that way" do
    family = users(:family_admin).family
    [ "Bank préstecs", "Préstecs", "Cafe", "Café" ].each { |name| family.categories.create!(name: name) }
    visit edit_transaction_split_path(@entry)

    within category_picker do
      { "prestecs" => "Préstecs", "cafe" => "Cafe", "café" => "Café", "cafe\u0301" => "Café" }.each do |query, picked|
        search = open_list
        search.set(query)
        assert_selector HIGHLIGHTED, count: 1, exact_text: picked
        search.send_keys(:enter)

        assert_selector "button[aria-expanded='false']", exact_text: picked
      end
    end
  end

  test "a space before or after a pasted name doesn't change what Enter picks" do
    family = users(:family_admin).family
    rent = [ "Bank Rent", "Rent", "Rent Insurance" ].map { |name| family.categories.create!(name: name) }.second
    income = categories(:income)
    visit edit_transaction_split_path(@entry)

    within category_picker do
      { "Rent " => rent, "Income" => income, " Rent" => rent }.each do |query, picked|
        search = open_list
        search.set(query)
        assert_selector HIGHLIGHTED, count: 1, exact_text: picked.name
        search.send_keys(:enter)

        assert_selector "button[aria-expanded='false']", exact_text: picked.name
        assert_equal picked.id, find("input[type='hidden']", visible: :all).value
      end
    end
  end

  test "the search box names the option Enter picks, for screen readers" do
    within category_picker do
      search = open_list
      assert_no_selector "input[aria-activedescendant]"
      assert_equal find("[role='listbox']")["id"], search["aria-controls"]

      search.send_keys("rest")
      assert_selector "input[aria-activedescendant='#{find(HIGHLIGHTED)["id"]}']"

      search.send_keys(:arrow_down)
      assert_no_selector "input[aria-activedescendant]"
    end
  end

  test "the Enter that ends a Chinese or Japanese composition in Safari doesn't pick a row" do
    within category_picker do
      search = open_list
      search.set("rest")
      assert_selector HIGHLIGHTED, count: 1, text: "Restaurants"

      # Safari sends that Enter after the composition ends, marked only by this key code.
      search.execute_script("this.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', keyCode: 229, bubbles: true, cancelable: true }))")
      assert_selector "button[aria-expanded='true']"
      assert_selector HIGHLIGHTED, count: 1, text: "Restaurants"
    end
  end

  test "typing on the closed field keeps the highlighted match in view, not the selected row" do
    family = users(:family_admin).family
    40.times { |n| family.categories.create!(name: format("Rest %02d", n)) }
    @entry.child_entries.sole.entryable.update!(category: family.categories.find_by!(name: "Rest 39"))
    visit edit_transaction_split_path(@entry)

    within category_picker do
      # Focusing the field from a script opens the list, so close it first.
      trigger.send_keys(:escape, "r")
      assert_selector "[data-select-target='menu'].opacity-100"
      assert_selector HIGHLIGHTED, count: 1

      assert find(HIGHLIGHTED).evaluate_script(<<~JS)
        (() => {
          const row = this.getBoundingClientRect(), list = this.closest("[role=listbox]").getBoundingClientRect()
          return row.top >= list.top - 1 && row.bottom <= list.bottom + 1
        })()
      JS
    end
  end

  test "the arrow keys drop the highlight, and going back to the search box brings it back for Enter" do
    within category_picker do
      search = open_list
      search.send_keys("rest")
      assert_selector HIGHLIGHTED, count: 1, text: "Restaurants"

      search.send_keys(:arrow_down)
      assert_selector "[role='option']:focus"
      assert_no_selector HIGHLIGHTED

      search.click
      assert_selector HIGHLIGHTED, count: 1, text: "Restaurants"
      search.send_keys(:enter)

      assert_selector "button[aria-expanded='false']", text: "Restaurants"
    end
  end

  test "the search box is as wide as the list, so the browser's clear button sits at its right edge" do
    visit settings_preferences_url

    within "[data-controller~='select']:has(#country_trigger)" do
      search = open_list
      list = find("[role='listbox']")

      assert_in_delta list.native.rect.width, search.native.rect.width, 2
    end
  end

  private
    HIGHLIGHTED = "[role='option'].bg-container-inset-hover"

    def category_picker
      find(".category-select-container [data-controller~='select']")
    end

    def trigger
      find("button[aria-haspopup='listbox']")
    end

    # The menu fades in, and its search box takes no input until then.
    def open_list
      trigger.click
      find("[data-select-target='menu'].opacity-100 input[type='search']").tap(&:click)
    end

    def assert_searching_for(query)
      assert_selector "input[type='search']:focus"
      assert_equal query, find("input[type='search']").value
    end
end
