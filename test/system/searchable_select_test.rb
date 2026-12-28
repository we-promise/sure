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
    family.categories.create!(name: "Bank income")
    family.categories.create!(name: "Fast restaurants", parent: categories(:food_and_drink))
    visit edit_transaction_split_path(@entry)

    within category_picker do
      { "income" => "Income",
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
