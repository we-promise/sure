require "test_helper"

class TransferMatchesControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper
  include GoalPledgeTestHelper

  setup do
    sign_in @user = users(:family_admin)
  end

  test "new only offers candidates from accounts the user can write to" do
    loan = accounts(:loan)
    loan.update!(owner: users(:family_member))
    # Accessible but not writable: candidates must be filtered by write access
    loan.account_shares.create!(user: @user, permission: "read_only")

    outflow_entry = create_transaction(amount: 100, account: accounts(:depository))
    hidden_inflow = create_transaction(amount: -100, account: loan, name: "Hidden member inflow")
    visible_inflow = create_transaction(amount: -100, account: accounts(:investment), name: "Visible own inflow")

    get new_transaction_transfer_match_path(outflow_entry)

    assert_response :success
    assert_select "[role=option][data-value=?]", visible_inflow.id
    assert_select "[role=option][data-value=?]", hidden_inflow.id, count: 0
  end

  test "new shows account logos and preselects the closest candidate and first account" do
    Setting.stubs(:brand_fetch_client_id).returns("test-client")
    accounts(:investment).update!(institution_domain: "example-broker.com")

    outflow_entry = create_transaction(amount: 100, account: accounts(:depository))
    inflow = create_transaction(amount: -100, account: accounts(:investment), name: "Broker inflow")

    get new_transaction_transfer_match_path(outflow_entry)

    assert_response :success
    assert_select "[role=option][data-value=?] img[src*='example-broker.com']", inflow.id
    assert_select "input[type=hidden][name='transfer_match[matched_entry_id]'][value=?]", inflow.id
    assert_select "input[type=hidden][name='transfer_match[target_account_id]']:not([value=''])"
  end

  test "new blurs the amounts in privacy mode, and shows the source in full" do
    outflow_entry = create_transaction(amount: 100, account: accounts(:depository), name: "A <b>long</b> name")
    inflow = create_transaction(amount: -100, account: accounts(:investment), name: "Broker inflow")

    get new_transaction_transfer_match_path(outflow_entry)

    assert_select "[role=option][data-value=?] .privacy-sensitive", inflow.id, text: "-$100.00"
    assert_select "button[disabled] span.whitespace-normal", text: /A <b>long<\/b> name/ do
      assert_select ".privacy-sensitive", text: "$100.00"
    end
    assert_select "button:not([disabled])[data-select-target=button] .truncate .privacy-sensitive", text: "-$100.00"
  end

  test "new preselects an unrejected candidate over a closer rejected one" do
    outflow_entry = create_transaction(amount: 123.45, account: accounts(:depository), date: Date.current)
    rejected_inflow = create_transaction(amount: -123.45, account: accounts(:investment), date: Date.current, name: "Rejected inflow")
    open_inflow = create_transaction(amount: -123.45, account: accounts(:credit_card), date: 1.day.ago.to_date, name: "Open inflow")
    RejectedTransfer.create!(inflow_transaction_id: rejected_inflow.entryable_id, outflow_transaction_id: outflow_entry.entryable_id)

    get new_transaction_transfer_match_path(outflow_entry)

    assert_response :success
    assert_select "[role=option][data-value=?]", rejected_inflow.id
    assert_select "input[type=hidden][name='transfer_match[matched_entry_id]'][value=?]", open_inflow.id
  end

  test "new preselects a suggested match and still lists the others" do
    outflow, wrong, right = suggested_match_with_alternative

    [ [ outflow, wrong ], [ wrong, outflow ] ].each do |entry, suggested|
      get new_transaction_transfer_match_path(entry)

      assert_response :success
      assert_select "input[type=hidden][name='transfer_match[matched_entry_id]'][value=?]", suggested.id
    end
    get new_transaction_transfer_match_path(outflow)
    assert_select "[role=option][data-value=?]", right.id
  end

  test "new still preselects a suggested match whose counterpart was excluded" do
    outflow, wrong, _right = suggested_match_with_alternative
    wrong.update!(excluded: true)

    get new_transaction_transfer_match_path(outflow)

    assert_select "input[type=hidden][name='transfer_match[matched_entry_id]'][value=?]", wrong.id
  end

  test "new keeps a suggested match whose account was disabled, unless it is read-only" do
    account = accounts(:investment)
    outflow = create_transaction(amount: 100, account: accounts(:depository))
    suggested = create_transaction(amount: -100, account: account, name: "Suggested")
    other = create_transaction(amount: -100, account: accounts(:connected), name: "Other")
    transfer = Transfer.create!(inflow_transaction: suggested.transaction, outflow_transaction: outflow.transaction, status: "pending")
    account.update!(status: "disabled")

    get new_transaction_transfer_match_path(outflow)
    assert_select "input[name='transfer_match[matched_entry_id]'][value=?]", suggested.id
    assert_select "[role=option][data-value=?]", other.id

    account.update!(owner: users(:family_member))
    account.account_shares.find_or_initialize_by(user: @user).update!(permission: "read_only")
    get new_transaction_transfer_match_path(outflow)
    assert_select "[role=option][data-value=?]", suggested.id, count: 0

    account.update!(owner: @user)
    post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: suggested.id } }
    assert transfer.reload.confirmed?
  end

  test "submitting the suggested match confirms it" do
    outflow, wrong, _right = suggested_match_with_alternative
    transfer = outflow.transaction.transfer
    transfer.update!(notes: "Keep me")

    assert_no_difference "Transfer.count" do
      post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: wrong.id } }
    end

    assert transfer.reload.confirmed?
    assert_equal "Keep me", transfer.notes
  end

  test "choosing another transaction replaces the suggested match" do
    outflow, wrong, right = suggested_match_with_alternative

    assert_no_difference [ "Transfer.count", "RejectedTransfer.count" ] do
      post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: right.id } }
    end

    transfer = outflow.transaction.reload.transfer
    assert transfer.confirmed?
    assert_equal right.transaction, transfer.inflow_transaction
    assert_nil wrong.transaction.reload.transfer
    assert_equal "standard", wrong.transaction.kind
  end

  test "a suggested match whose leg a sync classified can be replaced" do
    outflow, wrong, right = suggested_match_with_alternative
    wrong.transaction.update!(kind: "loan_payment")

    post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: right.id } }

    assert_equal right.transaction, outflow.transaction.reload.transfer.inflow_transaction
    assert_equal "loan_payment", wrong.transaction.reload.kind
  end

  test "creating a new counterpart replaces the suggested match" do
    outflow, wrong, _right = suggested_match_with_alternative

    assert_difference "Entry.count", 1 do
      post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "new", target_account_id: accounts(:investment).id } }
    end

    assert outflow.transaction.reload.transfer.confirmed?
    assert_nil wrong.transaction.reload.transfer
  end

  test "a dialog whose suggestion was turned down meanwhile matches nothing" do
    outflow, wrong, right = suggested_match_with_alternative
    suggestion = outflow.transaction.transfer
    get new_transaction_transfer_match_path(outflow)
    assert_select "input[type=hidden][name='transfer_match[suggested_transfer_id]'][value=?]", suggestion.id
    suggestion.reject!

    [ wrong, right ].each do |match|
      assert_no_difference "Transfer.count" do
        post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: match.id, suggested_transfer_id: suggestion.id } }
      end
      assert_match(/has changed since you opened it/, flash[:alert])
    end
    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "new", target_account_id: accounts(:investment).id, suggested_transfer_id: suggestion.id } }
    end
  end

  test "a dialog doesn't replace a newer suggestion than the one it showed" do
    outflow, wrong, right = suggested_match_with_alternative
    old_id = outflow.transaction.transfer.id
    outflow.transaction.transfer.destroy!
    newer = Transfer.create!(outflow_transaction: outflow.transaction.reload, inflow_transaction: right.transaction, status: "pending")

    post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: wrong.id, suggested_transfer_id: old_id } }

    assert_match(/has changed since you opened it/, flash[:alert])
    assert newer.reload.pending?
    assert_nil wrong.transaction.reload.transfer
  end

  test "the suggestion a dialog showed can be confirmed, twice too, or replaced" do
    outflow, wrong, _right = suggested_match_with_alternative
    suggestion = outflow.transaction.transfer
    2.times do
      post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: wrong.id, suggested_transfer_id: suggestion.id } }
      assert_equal I18n.t("transfer_matches.create.success"), flash[:notice]
    end
    assert suggestion.reload.confirmed?

    outflow, _wrong, right = suggested_match_with_alternative
    post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: right.id, suggested_transfer_id: outflow.transaction.transfer.id } }
    assert_equal right.transaction, outflow.transaction.reload.transfer.inflow_transaction
    assert outflow.transaction.transfer.confirmed?
  end

  test "without a suggestion the dialog names none and matches by hand" do
    outflow = create_transaction(amount: 100, account: accounts(:depository), name: "Savings")
    inflow = create_transaction(amount: -100, account: accounts(:investment), name: "Deposit")
    get new_transaction_transfer_match_path(outflow)
    assert_select "input[name='transfer_match[suggested_transfer_id]']", count: 0

    post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: inflow.id } }
    assert outflow.transaction.reload.transfer.confirmed?
  end

  test "a suggested match with notes is kept, with the reason" do
    outflow, wrong, right = suggested_match_with_alternative
    outflow.transaction.transfer.update!(notes: "From the rent account")

    post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: right.id } }

    assert_match(/notes or a fee/, flash[:alert])
    assert_equal wrong.transaction, outflow.transaction.reload.transfer.inflow_transaction
    assert_nil right.transaction.reload.transfer
  end

  test "a match that fails keeps the suggested one" do
    outflow, wrong, _right = suggested_match_with_alternative
    other = create_transaction(amount: -5, account: accounts(:investment))

    post transaction_transfer_match_path(outflow), params: { transfer_match: { method: "existing", matched_entry_id: other.id } }

    assert flash[:alert].present?
    assert outflow.transaction.reload.transfer.pending?
    assert_equal wrong.transaction, outflow.transaction.transfer.inflow_transaction
  end

  test "new preloads account logo dependencies for every select option" do
    outflow_entry = create_transaction(amount: 123.45, account: accounts(:depository))
    3.times do |i|
      account = @user.family.accounts.create!(name: "Logo account #{i}", currency: "USD", balance: 0, accountable: Depository.new, owner: @user)
      create_transaction(amount: -123.45, account: account)
    end
    option_account_ids = @user.family.accounts.where.not(id: outflow_entry.account_id).pluck(:id)

    # Batched IN (...) preloads are fine; a per-account lookup is the N+1.
    single_lookup_ids = []
    callback = lambda do |*, payload|
      next unless payload[:sql].match?(/FROM "(account_providers|active_storage_attachments)" WHERE .*"(account_id|record_id)" = \$1/)

      single_lookup_ids << payload[:binds].first.value
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      get new_transaction_transfer_match_path(outflow_entry)
    end

    assert_response :success
    assert_empty single_lookup_ids & option_account_ids
  end

  test "matches existing transaction and creates transfer" do
    inflow_transaction = create_transaction(amount: 100, account: accounts(:depository))
    outflow_transaction = create_transaction(amount: -100, account: accounts(:investment))

    assert_difference "Transfer.count", 1 do
      post transaction_transfer_match_path(inflow_transaction), params: {
        transfer_match: {
          method: "existing",
          matched_entry_id: outflow_transaction.id
        }
      }
    end

    assert_redirected_to transactions_url
    assert_equal "Transfer created", flash[:notice]
  end

  test "creates transfer for target account" do
    inflow_transaction = create_transaction(amount: 100, account: accounts(:depository))

    assert_difference [ "Transfer.count", "Entry.count", "Transaction.count" ], 1 do
      post transaction_transfer_match_path(inflow_transaction), params: {
        transfer_match: {
          method: "new",
          target_account_id: accounts(:investment).id
        }
      }
    end

    assert_redirected_to transactions_url
    assert_equal "Transfer created", flash[:notice]
  end

  test "a refund-linked transaction is refused with the reason, not an error" do
    purchase = create_transaction(amount: 200, account: accounts(:credit_card), date: 5.days.ago.to_date)
    refund = create_transaction(amount: -80, account: accounts(:depository), date: 2.days.ago.to_date)
    Refund.link!(refund: refund.transaction, purchase: purchase.transaction)

    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      post transaction_transfer_match_path(refund), params: {
        transfer_match: { method: "new", target_account_id: accounts(:investment).id }
      }
    end

    assert_redirected_to transactions_path
    assert_match(/refund/i, flash[:alert])
  end

  test "new transfer entry is protected from provider sync" do
    outflow_entry = create_transaction(amount: 100, account: accounts(:depository))

    post transaction_transfer_match_path(outflow_entry), params: {
      transfer_match: {
        method: "new",
        target_account_id: accounts(:investment).id
      }
    }

    transfer = Transfer.order(created_at: :desc).first
    new_entry = transfer.inflow_transaction.entry

    assert new_entry.user_modified?, "New transfer entry should be marked as user_modified to protect from provider sync"
  end

  test "assigns investment_contribution kind and category for investment destination" do
    # Outflow from depository (positive amount), target is investment
    outflow_entry = create_transaction(amount: 100, account: accounts(:depository))

    post transaction_transfer_match_path(outflow_entry), params: {
      transfer_match: {
        method: "new",
        target_account_id: accounts(:investment).id
      }
    }

    outflow_entry.reload
    outflow_txn = outflow_entry.entryable

    assert_equal "investment_contribution", outflow_txn.kind

    category = @user.family.investment_contributions_category
    assert_equal category, outflow_txn.category
  end

  # we-promise/sure#4226: marking a synced bank outflow as a transfer to a
  # manual account creates the deposit there, which must resolve its pledge.
  test "matching an outflow to a new inflow on a pledged account resolves the pledge" do
    investment = accounts(:investment)
    pledge = open_transfer_pledge(investment, amount: 120)
    outflow = create_transaction(amount: 120, account: accounts(:depository), name: "To brokerage")

    post transaction_transfer_match_path(outflow), params: {
      transfer_match: { method: "new", target_account_id: investment.id }
    }

    transfer = Transfer.find_by!(outflow_transaction_id: outflow.transaction.id)
    assert_equal transfer.inflow_transaction.id, pledge.reload.matched_transaction_id
  end

  test "matching an inflow to a new outflow leaves the inflow account's pledge open" do
    pledge = goal_pledges(:open_transfer)
    inflow = create_transaction(amount: -200, account: pledge.account, name: "From brokerage")

    post transaction_transfer_match_path(inflow), params: {
      transfer_match: { method: "new", target_account_id: accounts(:investment).id }
    }

    assert_equal "open", pledge.reload.status
  end

  test "new shows the transaction being matched with its account logo" do
    Setting.stubs(:brand_fetch_client_id).returns("test-client")
    accounts(:credit_card).update!(institution_domain: "example-card.com")
    inflow = create_transaction(amount: -100, account: accounts(:credit_card))

    get new_transaction_transfer_match_path(inflow)

    assert_response :success
    assert_select "button[disabled][data-select-target=button] img[src*='example-card.com']"
    assert_select "select[name='transfer_match[entry_id]']", count: 0
  end

  test "destroy dismisses the transfer hint by rejecting its pairs" do
    outflow = create_transaction(amount: 500, account: accounts(:depository))
    inflow = create_transaction(amount: -500, account: accounts(:credit_card))

    assert_difference -> { RejectedTransfer.count } => 1 do
      delete transaction_transfer_match_path(outflow), as: :turbo_stream
    end

    assert_response :success
    assert_match %(<turbo-stream action="remove" target="#{ActionView::RecordIdentifier.dom_id(outflow.transaction, :transfer_hint)}">), response.body
    assert RejectedTransfer.exists?(inflow_transaction_id: inflow.entryable_id, outflow_transaction_id: outflow.entryable_id)
  end

  test "destroy is refused on an account the user may only read" do
    loan = accounts(:loan)
    loan.update!(owner: users(:family_member))
    loan.account_shares.create!(user: @user, permission: "read_only")
    outflow = create_transaction(amount: 500, account: loan)
    create_transaction(amount: -500, account: accounts(:credit_card))

    assert_no_difference -> { RejectedTransfer.count } do
      delete transaction_transfer_match_path(outflow)
    end
  end

  private
    def suggested_match_with_alternative
      outflow = create_transaction(amount: 100, account: accounts(:depository), name: "Savings")
      wrong = create_transaction(amount: -100, account: accounts(:credit_card), name: "Wrong")
      right = create_transaction(amount: -100, account: accounts(:investment), name: "Right", date: 2.days.ago.to_date)
      Transfer.create!(outflow_transaction: outflow.transaction, inflow_transaction: wrong.transaction, status: "pending")
      [ outflow, wrong, right ].each { |entry| entry.transaction.reload }
    end
end
