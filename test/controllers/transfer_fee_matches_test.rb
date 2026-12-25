require "test_helper"

class TransferFeeMatchesTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in users(:family_admin)
    @debit = create_transaction(account: accounts(:depository), amount: 102)
    @credit = create_transaction(account: accounts(:connected), amount: -100)
  end

  test "a writable exact match takes priority over a fee suggestion" do
    exact = create_transaction(account: accounts(:investment), amount: -102)
    get new_transaction_transfer_match_path(@debit)
    assert_response :success
    assert_select "input[name='transfer_match[matched_entry_id]'][value=?]", exact.id
    assert_select "a[href*='fee_match_id']", count: 0
  end

  test "offers the review from either leg without writing, then requires an explicit fee choice" do
    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      [ [ @debit, @credit ], [ @credit, @debit ] ].each do |entry, other|
        get new_transaction_transfer_match_path(entry)
        assert_response :success
        assert_select "a[href=?]", new_transaction_transfer_match_path(entry, fee_match_id: other.id)
      end
      get new_transaction_transfer_match_path(@debit, fee_match_id: @credit.id)
      assert_response :success
      assert_select "turbo-frame#modal input[type=radio][required]", count: 2
      assert_select "input[type=radio][checked]", count: 0
      assert_includes response.body, "$100.00 transfer plus $2.00 fee"
    end

    token = css_select("#split_entry_#{@debit.id}").first["value"]
    assert_difference "Transfer.count", 1 do
      post_review(token)
    end
    assert_redirected_to transactions_url
    assert_equal 2, @credit.transaction.reload.transfer.derived_source_fee_amount
    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      post_review(token)
    end
    assert flash[:alert]
  end

  test "reviews charges on both accounts and refuses stale or tampered choices" do
    fee = create_transaction(account: @debit.account, amount: 2, name: "Wire charge")
    other = create_transaction(account: @credit.account, amount: 2, name: "Bank charge")
    get new_transaction_transfer_match_path(@debit, fee_match_id: @credit.id)
    assert_response :success
    assert_select "label", /Wire charge/
    assert_select "label", /Bank charge/
    token = css_select("#link_entry_#{fee.id}").first["value"]
    other_token = css_select("#link_entry_#{other.id}").first["value"]

    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      post_review(token + "bad")
      assert flash[:alert]
      fee.update!(amount: 3)
      post_review(token)
      assert flash[:alert]
    end
    assert_difference "Transfer.count", 1 do
      post_review(other_token)
    end
    assert_equal other.transaction, @debit.transaction.reload.transfer.matched_fee_transaction
  end

  test "an FX pair keeps the normal option and shows its rate and both fee currencies on review" do
    @credit.account.update!(currency: "EUR")
    @credit.update!(amount: -80, currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", rate: 0.8, date: @debit.date)

    get new_transaction_transfer_match_path(@debit)
    assert_select "input[name='transfer_match[matched_entry_id]'][value=?]", @credit.id
    assert_select "a[href=?]", new_transaction_transfer_match_path(@debit, fee_match_id: @credit.id)
    get new_transaction_transfer_match_path(@debit, fee_match_id: @credit.id)
    assert_includes response.body, "1 USD = 0.8 EUR"
    assert_includes response.body, "$2.00 fee (USD)"
    assert_includes response.body, "€1.60 fee (EUR)"
  end

  test "an ordinary FX candidate does not hide a local fee or its review" do
    foreign = accounts(:investment)
    foreign.update!(currency: "EUR")
    fx = create_transaction(account: foreign, amount: -80, currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", rate: 0.8, date: @debit.date)

    get new_transaction_transfer_match_path(@debit)
    assert_select "input[name='transfer_match[matched_entry_id]'][value=?]", fx.id
    assert_select "a[href=?]", new_transaction_transfer_match_path(@debit, fee_match_id: @credit.id)

    get new_transaction_transfer_match_path(@debit, fee_match_id: @credit.id)
    [ @debit, @credit ].each do |leg|
      radio = css_select("#split_entry_#{leg.id}").sole
      description = radio["aria-describedby"]
      assert_predicate description, :present?
      assert_includes css_select("##{description}").sole.text, leg.account.name
    end
  end

  test "the web editor cannot change or remove a matched charge until unlink" do
    fee = create_transaction(account: @debit.account, amount: 2)
    match = Transfer::FeeMatch.suggestions(@debit, user: users(:family_admin)).sole
    transfer = match.confirm!(review: match.review_for(@debit, existing: fee))
    patch transaction_url(fee), params: { entry: { amount: 9, entryable_type: "Transaction" } }
    assert_response :unprocessable_entity
    assert_equal 2, fee.reload.amount
    original_date = fee.date
    other = create_transaction(amount: 15)
    new_date = original_date - 1.day
    post transactions_bulk_update_url, params: { bulk_update: { entry_ids: [ fee.id, other.id ], date: new_date } }
    assert_equal original_date, fee.reload.date
    assert_equal new_date, other.reload.date
    post transactions_bulk_deletion_url, params: { bulk_delete: { entry_ids: [ fee.id ] } }
    assert flash[:alert]
    assert Entry.exists?(fee.id)
    delete transaction_url(fee)
    assert_redirected_to account_path(fee.account)
    assert flash[:alert]
    assert_equal 2, transfer.reload.total_fee
    transfer.destroy!
    delete transaction_url(fee)
    assert_not Entry.exists?(fee.id)
  end

  test "editing a transfer cannot delete a fee that belongs to the statement" do
    match = Transfer::FeeMatch.suggestions(@debit, user: users(:family_admin)).sole
    transfer = match.confirm!(review: match.review_for(@debit))
    patch transfer_path(transfer), params: { transfer: { source_fee_amount: 0 } }
    assert_equal I18n.t("transfers.update.matched_fee"), flash[:alert]
    assert_equal 2, transfer.reload.derived_source_fee_amount
    assert_equal 102, @debit.child_entries.sum(:amount)
  end

  private
    def post_review(token)
      post transaction_transfer_match_path(@debit), params: {
        transfer_match: { method: "fee", matched_entry_id: @credit.id, review: token }
      }
    end
end
