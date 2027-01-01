require "test_helper"

class SplitsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @entry = create_transaction(
      amount: 100,
      name: "Grocery Store",
      account: accounts(:depository)
    )
  end

  test "new renders split editor" do
    get new_transaction_split_path(@entry)
    assert_response :success
  end

  test "new groups subcategories immediately after their parent in the category selector" do
    get new_transaction_split_path(@entry)
    assert_response :success

    doc = Nokogiri::HTML::Document.parse(response.body)
    category_values = doc.css(".category-select-container [data-value]").map { |node| node["data-value"] }

    parent_index = category_values.index(categories(:food_and_drink).id)
    child_index = category_values.index(categories(:subcategory).id)

    assert_not_nil parent_index
    assert_not_nil child_index
    assert_equal parent_index + 1, child_index
  end

  test "new shows a subcategory with its parent" do
    get new_transaction_split_path(@entry)

    assert_response :success
    assert_select ".category-select-container [data-value='#{categories(:subcategory).id}'] [data-full-name]", text: "Food & Drink > Restaurants"
  end

  test "new gives each split row's pickers their own ids and labelled controls" do
    get new_transaction_split_path(@entry)
    assert_response :success

    doc = Nokogiri::HTML::Document.parse(response.body)
    ids = doc.css("[data-split-transaction-target='row'] [id]").map { |node| node["id"] }
    assert_empty ids.tally.select { |_id, count| count > 1 }.keys

    trigger = doc.at_css("#split_splits_0_category_id_trigger")
    assert_not_nil trigger
    assert_equal "split_splits_0_category_id_label split_splits_0_category_id_trigger", trigger["aria-labelledby"]

    %w[merchant_id tag_ids].each do |field|
      label = doc.at_css("label[for='split_splits_0_#{field}']")
      assert_not_nil label, "missing label for #{field}"
      assert_equal "button", doc.at_css("#split_splits_0_#{field}")&.name
    end
  end

  test "create with valid params splits transaction" do
    assert_difference "Entry.count", 2 do
      post transaction_split_path(@entry), params: {
        split: {
          splits: [
            { name: "Groceries", amount: "-70", category_id: categories(:food_and_drink).id },
            { name: "Household", amount: "-30", category_id: "" }
          ]
        }
      }
    end

    assert_redirected_to transactions_url
    assert_equal I18n.t("splits.create.success"), flash[:notice]
    assert @entry.reload.excluded?
    assert @entry.split_parent?
  end

  test "create with mismatched amounts rejects" do
    assert_no_difference "Entry.count" do
      post transaction_split_path(@entry), params: {
        split: {
          splits: [
            { name: "Part 1", amount: "-60", category_id: "" },
            { name: "Part 2", amount: "-20", category_id: "" }
          ]
        }
      }
    end

    assert_redirected_to transactions_url
    assert flash[:alert].present?
  end

  test "destroy unsplits transaction" do
    @entry.split!([
      { name: "Part 1", amount: 50, category_id: nil },
      { name: "Part 2", amount: 50, category_id: nil }
    ])

    assert_difference "Entry.count", -2 do
      delete transaction_split_path(@entry)
    end

    assert_redirected_to transactions_url
    assert_equal I18n.t("splits.destroy.success"), flash[:notice]
    refute @entry.reload.excluded?
  end

  test "create with income transaction applies correct sign" do
    income_entry = create_transaction(
      amount: -400,
      name: "Reimbursement",
      account: accounts(:depository)
    )

    assert_difference "Entry.count", 2 do
      post transaction_split_path(income_entry), params: {
        split: {
          splits: [
            { name: "Part 1", amount: "200", category_id: "" },
            { name: "Part 2", amount: "200", category_id: "" }
          ]
        }
      }
    end

    assert income_entry.reload.excluded?
    children = income_entry.child_entries
    assert_equal(-200, children.first.amount.to_i)
    assert_equal(-200, children.last.amount.to_i)
  end

  test "create with mixed sign amounts on expense" do
    assert_difference "Entry.count", 2 do
      post transaction_split_path(@entry), params: {
        split: {
          splits: [
            { name: "Main expense", amount: "-130", category_id: "" },
            { name: "Refund", amount: "30", category_id: "" }
          ]
        }
      }
    end

    assert @entry.reload.excluded?
    children = @entry.child_entries.order(:amount)
    assert_equal(-30, children.first.amount.to_i)
    assert_equal 130, children.last.amount.to_i
  end

  test "only family members can access splits" do
    other_family_entry = create_transaction(
      amount: 100,
      name: "Other",
      account: accounts(:depository)
    )

    # This should work since both belong to same family
    get new_transaction_split_path(other_family_entry)
    assert_response :success
  end

  test "create with excluded parameter sets child as excluded" do
    assert_difference "Entry.count", 2 do
      post transaction_split_path(@entry), params: {
        split: {
          splits: [
            { name: "Groceries", amount: "-70", category_id: categories(:food_and_drink).id, excluded: "true" },
            { name: "Household", amount: "-30", category_id: "", excluded: "false" }
          ]
        }
      }
    end

    assert_redirected_to transactions_url
    children = @entry.child_entries.order(:amount)
    # Household has amount 30 (smaller), Groceries has amount 70 (larger)
    # Household is NOT excluded, Groceries IS excluded
    refute children.first.excluded?
    assert children.last.excluded?
  end

  test "create with merchant and tags sets them on children" do
    assert_difference "Entry.count", 2 do
      post transaction_split_path(@entry), params: {
        split: {
          splits: [
            { name: "Groceries", amount: "-70", category_id: "", merchant_id: merchants(:amazon).id, tag_ids: [ tags(:one).id, tags(:two).id ] },
            { name: "Household", amount: "-30", category_id: "" }
          ]
        }
      }
    end

    children = @entry.child_entries.order(:amount)
    groceries = children.find { |c| c.name == "Groceries" }
    household = children.find { |c| c.name == "Household" }

    assert_equal merchants(:amazon).id, groceries.entryable.merchant_id
    assert_equal [ tags(:one), tags(:two) ].sort_by(&:id), groceries.entryable.tags.sort_by(&:id)
    assert_nil household.entryable.merchant_id
  end

  test "create ignores merchant and tags belonging to another family" do
    other_family = families(:empty)
    foreign_merchant = other_family.merchants.create!(name: "Foreign merchant", type: "FamilyMerchant")
    foreign_tag = other_family.tags.create!(name: "Foreign tag")

    assert_difference "Entry.count", 2 do
      post transaction_split_path(@entry), params: {
        split: {
          splits: [
            { name: "Groceries", amount: "-70", category_id: "", merchant_id: foreign_merchant.id, tag_ids: [ foreign_tag.id ] },
            { name: "Household", amount: "-30", category_id: "" }
          ]
        }
      }
    end

    groceries = @entry.child_entries.order(:amount).find { |c| c.name == "Groceries" }
    assert_nil groceries.entryable.merchant_id
    assert_empty groceries.entryable.tags
  end

  # Edit action tests
  test "edit renders with existing children pre-filled" do
    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    get edit_transaction_split_path(@entry)
    assert_response :success
  end

  test "edit lists split rows in the order they were entered" do
    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    queries = sql_queries { get edit_transaction_split_path(@entry) }
    assert_response :success
    # Without an ORDER BY PostgreSQL returns the rows in physical order.
    row_reads = queries.select { |sql| sql.include?('"entries"."parent_entry_id" =') && !sql.include?("SELECT 1 AS one") }
    assert row_reads.any?, "expected the split rows to be read"
    assert row_reads.all? { |sql| sql.include?('ORDER BY "entries"."created_at" ASC, "entries"."id" ASC') }, row_reads.join("\n")

    doc = Nokogiri::HTML::Document.parse(response.body)
    names = doc.css("[data-split-transaction-target='rowsContainer'] input[name$='[name]']").map { |input| input["value"] }
    assert_equal [ "Part 1", "Part 2" ], names
  end

  test "edit on a child redirects to parent edit" do
    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])
    child = @entry.child_entries.first

    get edit_transaction_split_path(child)
    assert_response :success
  end

  test "edit on a non-split entry redirects with alert" do
    get edit_transaction_split_path(@entry)
    assert_redirected_to transactions_url
    assert_equal I18n.t("splits.edit.not_split"), flash[:alert]
  end

  # Update action tests
  test "update modifies split entries" do
    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    patch transaction_split_path(@entry), params: {
      split: {
        splits: [
          { name: "Food", amount: "-50", category_id: categories(:food_and_drink).id },
          { name: "Transport", amount: "-30", category_id: "" },
          { name: "Other", amount: "-20", category_id: "" }
        ]
      }
    }

    assert_redirected_to transactions_url
    assert_equal I18n.t("splits.update.success"), flash[:notice]
    @entry.reload
    assert @entry.split_parent?
    assert_equal 3, @entry.child_entries.count
  end

  test "update with mismatched amounts rejects" do
    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    patch transaction_split_path(@entry), params: {
      split: {
        splits: [
          { name: "Part 1", amount: "-70", category_id: "" },
          { name: "Part 2", amount: "-20", category_id: "" }
        ]
      }
    }

    assert_redirected_to transactions_url
    assert flash[:alert].present?
    # Original splits should remain intact
    assert_equal 2, @entry.reload.child_entries.count
  end

  test "update with excluded parameter sets child as excluded" do
    @entry.split!([
      { name: "Groceries", amount: 70, category_id: nil },
      { name: "Household", amount: 30, category_id: nil }
    ])

    patch transaction_split_path(@entry), params: {
      split: {
        splits: [
          { name: "Groceries", amount: "-70", category_id: "", excluded: "true" },
          { name: "Household", amount: "-30", category_id: "", excluded: "false" }
        ]
      }
    }

    assert_redirected_to transactions_url
    children = @entry.child_entries.order(:amount)
    refute children.first.excluded?
    assert children.last.excluded?
  end

  test "update sets merchant and tags on children" do
    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])

    patch transaction_split_path(@entry), params: {
      split: {
        splits: [
          { name: "Part 1", amount: "-60", category_id: "", merchant_id: merchants(:netflix).id, tag_ids: [ tags(:three).id ] },
          { name: "Part 2", amount: "-40", category_id: "" }
        ]
      }
    }

    part_one = @entry.reload.child_entries.order(:amount).find { |c| c.name == "Part 1" }
    assert_equal merchants(:netflix).id, part_one.entryable.merchant_id
    assert_equal [ tags(:three) ], part_one.entryable.tags
  end

  # Destroy from child tests
  test "destroy from child resolves to parent and unsplits" do
    @entry.split!([
      { name: "Part 1", amount: 60, category_id: nil },
      { name: "Part 2", amount: 40, category_id: nil }
    ])
    child = @entry.child_entries.first

    assert_difference "Entry.count", -2 do
      delete transaction_split_path(child)
    end

    assert_redirected_to transactions_url
    assert_equal I18n.t("splits.destroy.success"), flash[:notice]
    refute @entry.reload.excluded?
  end

  test "the split editor does not name an account the user cannot open in a transfer fee's name" do
    fee = create_transfer_fee_to_hidden_account
    sign_in users(:family_member)

    get new_transaction_split_path(fee)

    assert_response :success
    assert_match "Transfer fee — Transfer to another account", response.body
    assert_no_match "Hidden Savings", response.body

    fee.split!([ { name: "Bank charge", amount: 1 }, { name: "FX charge", amount: 1 } ])
    get edit_transaction_split_path(fee)

    assert_response :success
    assert_match "Transfer fee — Transfer to another account", response.body
    assert_no_match "Hidden Savings", response.body
  end

  test "parts the owner splits from a transfer fee do not name an account a member cannot open" do
    fee = create_transfer_fee_to_hidden_account

    post transaction_split_path(fee), params: { split: { splits: [
      { name: fee.name, amount: "-1", category_id: "" },
      { name: fee.name, amount: "-1", category_id: "" }
    ] } }
    assert_redirected_to transactions_url
    part = fee.reload.child_entries.first
    assert_equal "Transfer fee — Transfer to Hidden Savings", part.name

    sign_in users(:family_member)

    get transactions_url
    assert_response :success
    assert_no_match "Hidden Savings", response.body

    [ entry_path(part), entry_path(fee), edit_transaction_split_path(fee) ].each do |path|
      get path
      assert_response :success
      assert_no_match "Hidden Savings", response.body, path
    end
  end

  test "editing only the split amounts preserves the names the owner saved" do
    fee = create_transfer_fee_to_hidden_account
    stored_names = [ fee.name, fee.name ]
    fee.split!(stored_names.map { |name| { name: name, amount: 1 } })
    sign_in users(:family_member)

    get edit_transaction_split_path(fee)
    assert_response :success
    names = css_select('input[data-split-transaction-target="nameInput"]').map { |field| field["value"] }.select(&:present?)
    assert_equal 2, names.size
    assert_no_match "Hidden Savings", response.body

    splits = names.zip(%w[-0.75 -1.25]).map { |name, amount| { name: name, amount: amount } }
    patch transaction_split_path(fee), params: { split: { splits: splits } }

    assert_response :redirect
    assert_equal [ BigDecimal("0.75"), BigDecimal("1.25") ], fee.reload.child_entries.order(:amount).pluck(:amount)
    assert_equal stored_names, fee.child_entries.order(:amount).pluck(:name)
  end

  test "a member renaming a part of a transfer fee's split stores the new name" do
    fee = create_transfer_fee_to_hidden_account
    fee.split!([ { name: fee.name, amount: 1 }, { name: fee.name, amount: 1 } ])
    sign_in users(:family_member)

    patch transaction_split_path(fee), params: { split: { splits: [
      { name: "Transfer fee — Transfer to another account", amount: "-1" },
      { name: "FX charge", amount: "-1" }
    ] } }

    assert_response :redirect
    assert_equal [ fee.name, "FX charge" ], fee.reload.child_entries.in_split_order.pluck(:name)
  end

  test "a member splitting a transfer fee with the name the editor prefills stores the fee's name" do
    fee = create_transfer_fee_to_hidden_account
    sign_in users(:family_member)

    get new_transaction_split_path(fee)
    name = css_select('input[data-split-transaction-target="nameInput"]').map { |field| field["value"] }.find(&:present?)
    assert_equal "Transfer fee — Transfer to another account", name

    post transaction_split_path(fee), params: { split: { splits: [
      { name: name, amount: "-1" },
      { name: name, amount: "-1" }
    ] } }

    assert_response :redirect
    assert_equal [ fee.name, fee.name ], fee.reload.child_entries.pluck(:name)
  end

  test "a member removing one of two parts that read the same keeps the other part's own name" do
    fee = create_transfer_fee_to_hidden_account
    fee.split!([ { name: "#{fee.name} REF A", amount: 1 }, { name: "#{fee.name} REF B", amount: 1 } ])
    sign_in users(:family_member)

    get edit_transaction_split_path(fee)
    assert_response :success
    rows = rendered_split_rows
    assert_equal 1, rows.map { |row| row[:name] }.uniq.size
    assert_no_match "Hidden Savings", response.body

    patch transaction_split_path(fee), params: { split: { splits: [ rows.second.merge(amount: "-2") ] } }

    assert_response :redirect
    assert_equal [ "#{fee.name} REF B" ], fee.reload.child_entries.pluck(:name)
  end

  test "a member saving a split form opened before the split was saved elsewhere keeps the stored names" do
    fee = create_transfer_fee_to_hidden_account
    fee.split!([ { name: fee.name, amount: 1 }, { name: fee.name, amount: 1 } ])
    sign_in users(:family_member)

    get edit_transaction_split_path(fee)
    rows = rendered_split_rows
    fee.reload.resplit!([ { name: fee.name, amount: 1 }, { name: fee.name, amount: 1 } ])
    assert_empty fee.reload.child_entries.where(id: rows.map { |row| row[:part_id] })

    patch transaction_split_path(fee), params: { split: { splits: rows.zip(%w[-0.5 -1.5]).map { |row, amount| row.merge(amount: amount) } } }

    assert_response :redirect
    assert_equal [ fee.name, fee.name ], fee.reload.child_entries.pluck(:name)
  end

  test "a part released from a transfer keeps reading without the hidden account after the split is edited" do
    entry = create_transaction(account: accounts(:depository), name: "Groceries", amount: 100)
    entry.split!([ { name: "Transfer to Hidden Savings", amount: 60 }, { name: "Food", amount: 40 } ])
    part = entry.child_entries.find_by!(name: "Transfer to Hidden Savings")
    hidden = accounts(:depository).family.accounts.create!(name: "Hidden Savings", owner: users(:family_admin), balance: 0,
                                                           currency: "USD", accountable: Depository.new)
    part.transaction.update_columns(extra: { "named_account" => { "account_id" => hidden.id, "account_name" => hidden.name, "name" => part.name } })
    sign_in users(:family_member)

    get edit_transaction_split_path(entry)
    assert_no_match "Hidden Savings", response.body
    rows = rendered_split_rows
    patch transaction_split_path(entry), params: { split: { splits: rows.zip(%w[-50 -50]).map { |row, amount| row.merge(amount: amount) } } }

    assert_response :redirect
    restored = entry.reload.child_entries.find_by!(name: "Transfer to Hidden Savings")
    assert_equal "Transfer to another account", restored.name_for(Account.accessible_by(users(:family_member)).pluck(:id).to_set)
  end

  test "destroy refuses while a part is linked as a transfer" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    link_split_part_to_loan(part)

    assert_no_difference "Entry.count" do
      delete transaction_split_path(@entry)
    end

    assert_redirected_to transactions_url
    assert_equal I18n.t("splits.edit.part_transferred"), flash[:alert]
    assert @entry.reload.split_parent?
  end

  test "update refuses while a part is linked as a transfer" do
    part = @entry.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    link_split_part_to_loan(part)

    patch transaction_split_path(@entry), params: {
      split: { splits: [ { name: "A", amount: "-50" }, { name: "B", amount: "-50" } ] }
    }

    assert_redirected_to transactions_url
    assert_equal I18n.t("splits.edit.part_transferred"), flash[:alert]
    assert_equal %w[Interest Principal], @entry.reload.child_entries.order(:name).pluck(:name)
  end

  private
    # The rows the split editor rendered for the existing parts, as the form
    # would send them back.
    def rendered_split_rows
      css_select('[data-split-transaction-target="rowsContainer"] [data-split-transaction-target="row"]').map do |row|
        { part_id: row.at_css("input[name$='[part_id]']")["value"], name: row.at_css("input[name$='[name]']")["value"] }
      end
    end

    def sql_queries(&block)
      queries = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { queries << payload[:sql] }, "sql.active_record", &block)
      queries
    end
end
