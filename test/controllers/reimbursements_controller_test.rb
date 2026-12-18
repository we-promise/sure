require "test_helper"

class ReimbursementsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    @bill = create_transaction(amount: 90, name: "Group dinner", account: accounts(:depository), category: categories(:food_and_drink))
    @repayment = create_transaction(amount: -60, name: "Repayment", account: accounts(:depository))
  end

  test "redirects users without preview access" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get new_transaction_reimbursement_url(@bill)

    assert_redirected_to root_path
  end

  test "new lists groupable transactions" do
    get new_transaction_reimbursement_url(@bill)

    assert_response :success
    assert_select "input[name='reimbursement[entry_ids][]'][value=?]", @repayment.id
  end

  test "new redirects to edit when the transaction is already grouped" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    get new_transaction_reimbursement_url(@repayment)

    assert_redirected_to edit_transaction_reimbursement_url(@repayment)
  end

  test "create groups the transaction with the selected ones" do
    assert_difference "Reimbursement.count", 1 do
      post transaction_reimbursement_url(@bill), params: { reimbursement: { entry_ids: [ @repayment.id ] } }
    end

    assert_redirected_to transactions_url
    assert_equal I18n.t("reimbursements.create.success"), flash[:notice]
    assert @bill.reload.split_parent?
    assert @repayment.reload.excluded?
  end

  test "create reports why a group is refused" do
    assert_no_difference "Reimbursement.count" do
      post transaction_reimbursement_url(@bill), params: { reimbursement: { entry_ids: [] } }
    end

    assert_equal I18n.t("activerecord.errors.models.reimbursement.attributes.base.needs_outflow_and_inflow"), flash[:alert]
  end

  test "create refuses transactions the user can't see" do
    foreign_account = families(:empty).accounts.create!(name: "Foreign", balance: 0, currency: "USD", accountable: Depository.new)
    foreign = create_transaction(account: foreign_account, amount: -10)

    assert_no_difference "Reimbursement.count" do
      post transaction_reimbursement_url(@bill), params: { reimbursement: { entry_ids: [ foreign.id ] } }
    end

    assert_equal I18n.t("reimbursements.not_found"), flash[:alert]
  end

  test "edit renders the members and their shares" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    get edit_transaction_reimbursement_url(@bill)

    assert_response :success
    assert_select "input[name='reimbursement[shares][#{@bill.id}]']"
  end

  test "update adds a late repayment with explicit shares" do
    reimbursement = Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])
    late = create_transaction(amount: -20, name: "Late", account: accounts(:depository))

    patch transaction_reimbursement_url(@bill), params: {
      reimbursement: { entry_ids: [ @bill.id, @repayment.id, late.id ], shares: { @bill.id => "80" } }
    }

    assert_redirected_to transactions_url
    assert_equal 80, reimbursement.reload.outflow_members.first.share
    assert late.reload.excluded?
  end

  test "destroy ungroups, even without preview access" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    assert_difference "Reimbursement.count", -1 do
      delete transaction_reimbursement_url(@repayment)
    end

    assert_redirected_to transactions_url
    assert_not @bill.reload.split_parent?
    assert_not @repayment.reload.excluded?
  end

  test "transaction page offers grouping to preview users and shows the group" do
    get transaction_url(@bill)
    assert_select "a[href=?]", new_transaction_reimbursement_path(@bill)

    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    get transaction_url(@repayment)
    assert_select "a[href=?]", edit_transaction_reimbursement_path(@repayment)
    assert_select "input[name='entry[excluded]']", count: 0
  end

  test "edit offers share inputs for candidate expenses" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])
    taxi = create_transaction(amount: 30, name: "Taxi", account: accounts(:depository))

    get edit_transaction_reimbursement_url(@bill)

    assert_select "input[name='reimbursement[shares][#{taxi.id}]']"
  end

  test "the drawer blurs the reimbursed share in privacy mode" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    get transaction_url(@bill)

    assert_select "span.privacy-sensitive", text: /60/
  end

  test "members on accounts the user can't see stay hidden and can't be changed" do
    private_account = @user.family.accounts.create!(name: "Private", balance: 0, currency: "USD", accountable: Depository.new, owner: @user)
    private_repayment = create_transaction(amount: -20, name: "Private repayment", account: private_account)
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment, private_repayment ])

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member

    get transaction_url(@bill)
    assert_response :success
    assert_no_match "Private repayment", response.body
    assert_select "p", text: I18n.t("reimbursements.summary.hidden", count: 1)
    assert_select "a[href=?]", edit_transaction_reimbursement_path(@bill), count: 0

    get edit_transaction_reimbursement_url(@bill)
    assert_redirected_to transactions_url
    assert_equal I18n.t("reimbursements.hidden_members"), flash[:alert]

    assert_no_difference "Reimbursement.count" do
      delete transaction_reimbursement_url(@bill)
    end
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert private_repayment.reload.excluded?
  end

  test "update and destroy report a reimbursed part linked as a transfer" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])
    Reimbursement.any_instance.stubs(:ungroup!).raises(Entry::SplitPartTransferredError)

    delete transaction_reimbursement_url(@bill)

    assert_redirected_to transactions_url
    assert_equal I18n.t("reimbursements.part_transferred"), flash[:alert]
  end

  test "a grouped transaction can't be deleted, alone or in bulk" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    assert_no_difference "Entry.count" do
      delete transaction_url(@repayment)
    end
    assert_equal I18n.t("account.entries.destroy.reimbursed"), flash[:alert]

    assert_no_difference "Entry.count" do
      post transactions_bulk_deletion_url, params: { bulk_delete: { entry_ids: [ @bill.id, @repayment.id ] } }
    end
    assert_equal I18n.t("transactions.bulk_deletions.create.reimbursed", count: 2), flash[:alert]
  end

  test "a grouped repayment's amount can't be edited" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    patch transaction_url(@repayment), params: { entry: { amount: 20, nature: "inflow", entryable_type: "Transaction" } }

    assert_equal(-60, @repayment.reload.amount)
  end

  test "edit fills in explicit shares so an unchanged save keeps them" do
    taxi = create_transaction(amount: 30, name: "Taxi", account: accounts(:depository))
    Reimbursement.group!(family: @user.family, entries: [ @bill, taxi, @repayment ], shares: { @bill.id => "50", taxi.id => "10" })

    get edit_transaction_reimbursement_url(@bill)

    assert_select "input[name='reimbursement[shares][#{@bill.id}]'][value='50.00']"
    assert_select "input[name='reimbursement[shares][#{taxi.id}]'][value='10.00']"
  end

  test "edit leaves proportional shares blank" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    get edit_transaction_reimbursement_url(@bill)

    assert_select "input[name='reimbursement[shares][#{@bill.id}]']:not([value])"
  end

  test "new searches candidates by name" do
    create_transaction(amount: -5, name: "Coffee", account: accounts(:depository))

    get new_transaction_reimbursement_url(@bill, q: "repay")

    assert_select "input[name='reimbursement[entry_ids][]'][value=?]", @repayment.id
    assert_select "input[name='reimbursement[entry_ids][]']", count: 2
  end

  test "a grouped repayment's date can't be edited" do
    Reimbursement.group!(family: @user.family, entries: [ @bill, @repayment ])

    assert_no_changes -> { @repayment.reload.date } do
      patch transaction_url(@repayment), params: { entry: { date: 10.days.ago.to_date, entryable_type: "Transaction" } }
    end
  end

  test "a search keeps ticked transactions listed and ticked" do
    taxi = create_transaction(amount: 30, name: "Taxi", account: accounts(:depository))

    get new_transaction_reimbursement_url(@bill, q: "repay", reimbursement: { draft: "1", entry_ids: [ taxi.id ] })

    assert_select "input[name='reimbursement[entry_ids][]'][value=?][checked]", taxi.id
    assert_select "input[name='reimbursement[entry_ids][]'][value=?]:not([checked])", @repayment.id
  end

  test "a search in edit keeps unticked members and typed shares" do
    taxi = create_transaction(amount: 30, name: "Taxi", account: accounts(:depository))
    Reimbursement.group!(family: @user.family, entries: [ @bill, taxi, @repayment ])

    get edit_transaction_reimbursement_url(@bill, q: "x", reimbursement: { draft: "1", entry_ids: [ @bill.id, @repayment.id ], shares: { @bill.id => "45" } })

    assert_select "input[name='reimbursement[entry_ids][]'][value=?]:not([checked])", taxi.id
    assert_select "input[name='reimbursement[shares][#{@bill.id}]'][value='45']"
  end

  test "show more lists candidates past the limit and keeps the draft" do
    coffees = Array.new(Reimbursement::CANDIDATE_LIMIT) { create_transaction(amount: 5, name: "Coffee", date: @bill.date, account: accounts(:depository)) }
    @repayment.update!(date: @bill.date - 60.days)

    get new_transaction_reimbursement_url(@bill)

    assert_select "input[name='reimbursement[entry_ids][]'][value=?]", @repayment.id, count: 0
    assert_select "button[form='reimbursement-search'][name='limit'][value=?]", (Reimbursement::CANDIDATE_LIMIT * 2).to_s

    get new_transaction_reimbursement_url(@bill, limit: Reimbursement::CANDIDATE_LIMIT * 2, reimbursement: { draft: "1", entry_ids: [ coffees.first.id ] })

    assert_select "input[name='reimbursement[entry_ids][]'][value=?]", @repayment.id
    assert_select "input[name='reimbursement[entry_ids][]'][value=?][checked]", coffees.first.id
    assert_select "button[name='limit']", count: 0
  end

  test "edit renders an explicit group with a zero-share expense" do
    taxi = create_transaction(amount: 30, name: "Taxi", account: accounts(:depository))
    Reimbursement.group!(family: @user.family, entries: [ @bill, taxi, @repayment ], shares: { @bill.id => "60", taxi.id => "0" })

    get edit_transaction_reimbursement_url(@bill)

    assert_response :success
    assert_select "input[name='reimbursement[shares][#{taxi.id}]'][value='0.00']"
  end

  test "saving the edit form unchanged keeps four-decimal shares" do
    taxi = create_transaction(amount: 30, name: "Taxi", account: accounts(:depository))
    reimbursement = Reimbursement.group!(family: @user.family, entries: [ @bill, taxi, @repayment ], shares: { @bill.id => "40.0040", taxi.id => "19.9960" })

    get edit_transaction_reimbursement_url(@bill)
    shares = [ @bill, taxi ].to_h do |entry|
      [ entry.id, css_select("input[name='reimbursement[shares][#{entry.id}]']").first["value"] ]
    end

    patch transaction_reimbursement_url(@bill), params: { reimbursement: { entry_ids: [ @bill.id, taxi.id, @repayment.id ], shares: shares } }

    assert_equal [ BigDecimal("19.996"), BigDecimal("40.004") ], reimbursement.reload.outflow_members.map(&:share).sort
  end
end
