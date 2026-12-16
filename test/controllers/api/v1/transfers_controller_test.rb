# frozen_string_literal: true

require "test_helper"

class Api::V1::TransfersControllerTest < ActionDispatch::IntegrationTest
  include GoalPledgeTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @user.api_keys.active.destroy_all

    @api_key = ApiKey.create!(
      user: @user,
      name: "Test Read Key",
      scopes: [ "read" ],
      source: "web",
      display_key: "test_read_#{SecureRandom.hex(8)}"
    )

    @account = @family.accounts.create!(
      name: "Transfer Checking",
      accountable: Depository.new,
      balance: 500,
      currency: "USD"
    )
    @destination_account = @family.accounts.create!(
      name: "Transfer Savings",
      accountable: Depository.new,
      balance: 1000,
      currency: "USD"
    )

    outflow = create_transaction(@account, amount: 100, date: Date.parse("2024-01-15"), name: "Transfer to savings")
    inflow = create_transaction(@destination_account, amount: -100, date: Date.parse("2024-01-15"), name: "Transfer from checking")
    @transfer = Transfer.create!(
      outflow_transaction: outflow,
      inflow_transaction: inflow,
      status: "confirmed",
      notes: "Confirmed by user"
    )

    other_family = families(:empty)
    other_account = other_family.accounts.create!(name: "Other Checking", accountable: Depository.new, balance: 0, currency: "USD")
    other_destination = other_family.accounts.create!(name: "Other Savings", accountable: Depository.new, balance: 0, currency: "USD")
    other_outflow = create_transaction(other_account, amount: 50, date: Date.parse("2024-01-15"), name: "Other outflow")
    other_inflow = create_transaction(other_destination, amount: -50, date: Date.parse("2024-01-15"), name: "Other inflow")
    @other_transfer = Transfer.create!(outflow_transaction: other_outflow, inflow_transaction: other_inflow)
  end

  test "lists transfers scoped to the current family" do
    get api_v1_transfers_url, headers: api_headers(@api_key)

    assert_response :success
    response_data = JSON.parse(response.body)
    assert response_data.key?("transfers")
    assert response_data.key?("pagination")
    assert_includes response_data["transfers"].map { |transfer| transfer["id"] }, @transfer.id
    assert_not_includes response_data["transfers"].map { |transfer| transfer["id"] }, @other_transfer.id
  end

  test "permits read write scope" do
    read_write_key = ApiKey.create!(
      user: @user,
      name: "Test Read Write Key",
      scopes: [ "read_write" ],
      source: "mobile",
      display_key: "test_read_write_#{SecureRandom.hex(8)}"
    )

    get api_v1_transfers_url, headers: api_headers(read_write_key)

    assert_response :success
  end

  test "shows a transfer" do
    get api_v1_transfer_url(@transfer), headers: api_headers(@api_key)

    assert_response :success
    response_data = JSON.parse(response.body)
    assert_equal @transfer.id, response_data["id"]
    assert_equal "confirmed", response_data["status"]
    assert_equal "Confirmed by user", response_data["notes"]
    assert_equal "Transfer Savings", response_data.dig("inflow_transaction", "account", "name")
    assert_equal "Transfer Checking", response_data.dig("outflow_transaction", "account", "name")
    assert response_data.key?("amount_cents")
    assert_equal "0.0", response_data["source_fee_amount"]
    assert_equal "0.0", response_data["destination_fee_amount"]
    assert response_data.key?("source_fee_currency")
    assert response_data.key?("destination_fee_currency")
  end

  test "returns not found for another family's transfer" do
    get api_v1_transfer_url(@other_transfer), headers: api_headers(@api_key)

    assert_response :not_found
    response_data = JSON.parse(response.body)
    assert_equal "record_not_found", response_data["error"]
  end

  test "returns not found for malformed transfer id" do
    get api_v1_transfer_url("not-a-uuid"), headers: api_headers(@api_key)

    assert_response :not_found
    response_data = JSON.parse(response.body)
    assert_equal "record_not_found", response_data["error"]
  end

  test "filters transfers by status" do
    get api_v1_transfers_url, params: { status: "confirmed" }, headers: api_headers(@api_key)

    assert_response :success
    response_data = JSON.parse(response.body)
    assert_equal [ @transfer.id ], response_data["transfers"].map { |transfer| transfer["id"] }
  end

  test "filters transfers by account_id" do
    get api_v1_transfers_url, params: { account_id: @account.id }, headers: api_headers(@api_key)

    assert_response :success
    response_data = JSON.parse(response.body)
    assert_includes response_data["transfers"].map { |transfer| transfer["id"] }, @transfer.id
  end

  test "rejects malformed account_id filter" do
    get api_v1_transfers_url, params: { account_id: "not-a-uuid" }, headers: api_headers(@api_key)

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert_equal "validation_failed", response_data["error"]
  end

  test "rejects invalid status filter" do
    get api_v1_transfers_url, params: { status: "settled" }, headers: api_headers(@api_key)

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert_equal "validation_failed", response_data["error"]
  end

  test "filters transfers when either transaction side date matches" do
    matched_outflow = create_transaction(@account, amount: 75, date: Date.parse("2024-02-10"), name: "Dated outflow")
    matched_inflow = create_transaction(@destination_account, amount: -75, date: Date.parse("2024-02-10"), name: "Dated inflow")
    date_matched_transfer = Transfer.create!(outflow_transaction: matched_outflow, inflow_transaction: matched_inflow)

    partial_outflow = create_transaction(@account, amount: 80, date: Date.parse("2024-02-10"), name: "Partial outflow")
    partial_inflow = create_transaction(@destination_account, amount: -80, date: Date.parse("2024-02-12"), name: "Partial inflow")
    partial_date_transfer = Transfer.create!(outflow_transaction: partial_outflow, inflow_transaction: partial_inflow)

    get api_v1_transfers_url,
        params: { start_date: "2024-02-10", end_date: "2024-02-10" },
        headers: api_headers(@api_key)

    assert_response :success
    transfer_ids = JSON.parse(response.body)["transfers"].map { |transfer| transfer["id"] }
    assert_includes transfer_ids, date_matched_transfer.id
    assert_includes transfer_ids, partial_date_transfer.id
    assert_not_includes transfer_ids, @transfer.id
  end

  test "requires authentication" do
    get api_v1_transfers_url

    assert_response :unauthorized
  end

  test "requires read scope" do
    # ApiKey.create! rejects empty scopes; bypass validation to exercise runtime authorization.
    api_key_without_read = ApiKey.new(
      user: @user,
      name: "No Read Key",
      scopes: [],
      source: "mobile",
      display_key: "no_read_#{SecureRandom.hex(8)}"
    )
    api_key_without_read.save!(validate: false)

    get api_v1_transfers_url, headers: api_headers(api_key_without_read)

    assert_response :forbidden
  ensure
    api_key_without_read&.destroy
  end

  test "reads the date filters with the date reader" do
    %i[start_date end_date].each do |key|
      get api_v1_transfers_url, params: { key => "not-a-date" }, headers: api_headers(@api_key)

      assert_response :unprocessable_entity, key
      assert_equal "#{key} must be a date in YYYY-MM-DD format", JSON.parse(response.body)["message"]
    end
  end

  test "rejects empty filter values" do
    %i[status account_id start_date end_date].each do |key|
      get api_v1_transfers_url, params: { key => "" }, headers: api_headers(@api_key)

      assert_response :unprocessable_entity, "#{key}= should be rejected"
      assert_equal "validation_failed", JSON.parse(response.body)["error"]
    end
  end

  test "returns nothing for an account of another family" do
    other_account = families(:empty).accounts.create!(name: "Foreign", accountable: Depository.new, balance: 0, currency: "USD")

    get api_v1_transfers_url, params: { account_id: other_account.id }, headers: api_headers(@api_key)

    assert_response :success
    assert_empty JSON.parse(response.body)["transfers"]
  end

  test "hides transfers touching an account the user cannot access" do
    private_account = @family.accounts.create!(
      name: "Member Private", accountable: Depository.new, balance: 0, currency: "USD", owner: users(:family_member)
    )
    outflow = create_transaction(@account, amount: 60, date: Date.parse("2024-01-20"), name: "To private")
    inflow = create_transaction(private_account, amount: -60, date: Date.parse("2024-01-20"), name: "From shared")
    hidden = Transfer.create!(outflow_transaction: outflow, inflow_transaction: inflow)

    get api_v1_transfers_url, params: { account_id: @account.id }, headers: api_headers(@api_key)
    assert_response :success
    assert_not_includes JSON.parse(response.body)["transfers"].map { |transfer| transfer["id"] }, hidden.id

    get api_v1_transfers_url, params: { account_id: private_account.id }, headers: api_headers(@api_key)
    assert_response :success
    assert_empty JSON.parse(response.body)["transfers"]
  end

  test "filters pending transfers" do
    get api_v1_transfers_url, params: { status: "pending" }, headers: api_headers(@api_key)

    assert_response :success
    assert_not_includes JSON.parse(response.body)["transfers"].map { |transfer| transfer["id"] }, @transfer.id
  end

  test "match links two existing transactions as a transfer" do
    outflow = create_transaction(@account, amount: 40, date: Date.current - 2.days, name: "To savings", kind: "standard")
    inflow = create_transaction(@destination_account, amount: -40, date: Date.current - 1.day, name: "From checking", kind: "standard")

    assert_difference "Transfer.count", 1 do
      post match_api_v1_transfers_url,
           params: { transaction_id: outflow.id, counterpart_transaction_id: inflow.id },
           headers: api_headers(write_key)
    end

    assert_response :created
    transfer = Transfer.find(JSON.parse(response.body)["id"])
    assert_equal [ inflow.id, outflow.id ], [ transfer.inflow_transaction_id, transfer.outflow_transaction_id ]
    assert transfer.confirmed?
    assert_equal "funds_movement", inflow.reload.kind
  end

  test "match with a target account books the other side there" do
    outflow = create_transaction(@account, amount: 25, date: Date.current, name: "Moved out", kind: "standard")

    assert_difference [ "Transfer.count", "@destination_account.entries.count" ], 1 do
      post match_api_v1_transfers_url,
           params: { transaction_id: outflow.id, target_account_id: @destination_account.id },
           headers: api_headers(write_key)
    end

    assert_response :created
    inflow_entry = Transfer.find(JSON.parse(response.body)["id"]).inflow_transaction.entry
    assert_equal @destination_account, inflow_entry.account
    assert_equal(-25, inflow_entry.amount)
  end

  test "match confirms a pending auto-match of the same pair and is idempotent" do
    outflow = create_transaction(@account, amount: 60, date: Date.current, name: "Out", kind: "standard")
    inflow = create_transaction(@destination_account, amount: -60, date: Date.current, name: "In", kind: "standard")
    pending = Transfer.create!(outflow_transaction: outflow, inflow_transaction: inflow, status: "pending")
    # Only the confirming request enqueues a sync, as the web form does.
    Transfer.any_instance.expects(:sync_account_later).once

    2.times do
      assert_no_difference "Transfer.count" do
        post match_api_v1_transfers_url,
             params: { transaction_id: inflow.id, counterpart_transaction_id: outflow.id },
             headers: api_headers(write_key)
      end
      assert_response :ok
      assert_equal pending.id, JSON.parse(response.body)["id"]
    end
    assert pending.reload.confirmed?
  end

  test "match returns validation errors when a pending pair's dates no longer match" do
    outflow = create_transaction(@account, amount: 60, date: Date.current, name: "Out", kind: "standard")
    inflow = create_transaction(@destination_account, amount: -60, date: Date.current, name: "In", kind: "standard")
    pending = Transfer.create!(outflow_transaction: outflow, inflow_transaction: inflow, status: "pending")
    outflow.entry.update!(date: 31.days.ago.to_date)

    post match_api_v1_transfers_url,
         params: { transaction_id: outflow.id, counterpart_transaction_id: inflow.id },
         headers: api_headers(write_key)

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
    assert pending.reload.pending?
    assert_equal "standard", outflow.reload.kind
    assert_equal "standard", inflow.reload.kind
  end

  test "match refuses transactions that cannot form a transfer" do
    outflow = create_transaction(@account, amount: 40, date: Date.current, name: "Out", kind: "standard")
    mismatched = create_transaction(@destination_account, amount: -41, date: Date.current, name: "In", kind: "standard")

    assert_no_difference "Transfer.count" do
      post match_api_v1_transfers_url,
           params: { transaction_id: outflow.id, counterpart_transaction_id: mismatched.id },
           headers: api_headers(write_key)
    end

    assert_response :unprocessable_entity
    assert_equal "not_a_candidate", JSON.parse(response.body)["code"]
  end

  test "match refuses a transaction that is already in another transfer" do
    other_inflow = create_transaction(@destination_account, amount: -100, date: Date.parse("2024-01-15"), name: "Other", kind: "standard")

    [ [ @transfer.outflow_transaction_id, other_inflow.id ], [ other_inflow.id, @transfer.outflow_transaction_id ] ].each do |source_id, counterpart_id|
      post match_api_v1_transfers_url,
           params: { transaction_id: source_id, counterpart_transaction_id: counterpart_id },
           headers: api_headers(write_key)

      assert_response :unprocessable_entity
      assert_match "already part of a transfer", JSON.parse(response.body)["message"]
    end
  end

  test "match needs exactly one of counterpart or target account" do
    outflow = create_transaction(@account, amount: 10, date: Date.current, name: "Out", kind: "standard")

    [ {}, { counterpart_transaction_id: SecureRandom.uuid, target_account_id: @destination_account.id } ].each do |extra|
      post match_api_v1_transfers_url, params: { transaction_id: outflow.id, **extra }, headers: api_headers(write_key)
      assert_response :unprocessable_entity
    end
  end

  test "match returns not found for another family's transaction or account" do
    outflow = create_transaction(@account, amount: 50, date: Date.parse("2024-01-15"), name: "Out", kind: "standard")

    post match_api_v1_transfers_url,
         params: { transaction_id: outflow.id, counterpart_transaction_id: @other_transfer.inflow_transaction_id },
         headers: api_headers(write_key)
    assert_response :not_found

    post match_api_v1_transfers_url,
         params: { transaction_id: outflow.id, target_account_id: @other_transfer.inflow_transaction.entry.account_id },
         headers: api_headers(write_key)
    assert_response :not_found

    post match_api_v1_transfers_url,
         params: { transaction_id: "not-a-uuid", target_account_id: @destination_account.id },
         headers: api_headers(write_key)
    assert_response :not_found
  end

  test "match and destroy need the read_write scope" do
    outflow = create_transaction(@account, amount: 10, date: Date.current, name: "Out", kind: "standard")

    post match_api_v1_transfers_url,
         params: { transaction_id: outflow.id, target_account_id: @destination_account.id },
         headers: api_headers(@api_key)
    assert_response :forbidden

    delete api_v1_transfer_url(@transfer), headers: api_headers(@api_key)
    assert_response :forbidden
    assert Transfer.exists?(@transfer.id)
  end

  test "match and destroy require authentication" do
    post match_api_v1_transfers_url, params: { transaction_id: SecureRandom.uuid }
    assert_response :unauthorized

    delete api_v1_transfer_url(@transfer)
    assert_response :unauthorized
  end

  test "match and destroy are forbidden on an account shared with the caller read-only" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(user: member, name: "Member RW", scopes: %w[read_write], source: "web",
                                display_key: "member_rw_#{SecureRandom.hex(8)}")
    shared = @family.accounts.create!(name: "Read-only Shared", owner: @user, balance: 0, currency: "USD", accountable: Depository.new)
    shared.account_shares.create!(user: member, permission: "read_only", include_in_finances: true)
    own = @family.accounts.create!(name: "Member Checking", owner: member, balance: 0, currency: "USD", accountable: Depository.new)
    shared_outflow = create_transaction(shared, amount: 30, date: Date.current, name: "Out", kind: "standard")
    own_inflow = create_transaction(own, amount: -30, date: Date.current, name: "In", kind: "standard")

    assert_no_difference "Transfer.count" do
      post match_api_v1_transfers_url,
           params: { transaction_id: own_inflow.id, counterpart_transaction_id: shared_outflow.id },
           headers: api_headers(member_key)
      assert_response :forbidden
      assert_equal "forbidden", JSON.parse(response.body)["error"]

      post match_api_v1_transfers_url,
           params: { transaction_id: own_inflow.id, target_account_id: shared.id },
           headers: api_headers(member_key)
      assert_response :forbidden
    end

    transfer = Transfer.create!(outflow_transaction: shared_outflow, inflow_transaction: own_inflow, status: "confirmed")
    delete api_v1_transfer_url(transfer), headers: api_headers(member_key)
    assert_response :forbidden
    assert_equal "You do not have permission to delete this transfer", JSON.parse(response.body)["message"]
    assert Transfer.exists?(transfer.id)
  end

  test "match does not find a transaction in a hidden account" do
    @account.update!(status: "disabled")
    outflow = create_transaction(@account, amount: 25, date: Date.current, name: "Moved out", kind: "standard")

    assert_no_difference "Transfer.count" do
      post match_api_v1_transfers_url,
           params: { transaction_id: outflow.id, target_account_id: @destination_account.id },
           headers: api_headers(write_key)
    end

    assert_response :not_found
  end

  test "match with a target account resolves an open transfer pledge there" do
    investment = accounts(:investment)
    pledge = open_transfer_pledge(investment, amount: 120)
    outflow = create_transaction(@account, amount: 120, date: Date.current, name: "To brokerage", kind: "standard")

    post match_api_v1_transfers_url,
         params: { transaction_id: outflow.id, target_account_id: investment.id },
         headers: api_headers(write_key)

    assert_response :created
    transfer = Transfer.find(JSON.parse(response.body)["id"])
    assert_equal transfer.inflow_transaction.id, pledge.reload.matched_transaction_id
  end

  test "match returns the transfer when a concurrent request linked the same pair first" do
    outflow = create_transaction(@account, amount: 70, date: Date.current, name: "Out", kind: "standard")
    inflow = create_transaction(@destination_account, amount: -70, date: Date.current, name: "In", kind: "standard")

    # The other request links the pair between this one's check and its lock.
    racing_matcher = Object.new
    racing_matcher.define_singleton_method(:match_with!) do |_counterpart|
      Transfer.create!(outflow_transaction: outflow, inflow_transaction: inflow, status: "pending")
      raise Transfer::Matcher::Error.new(:already_linked, "The transaction is already part of a transfer.")
    end
    Transfer::Matcher.stubs(:new).returns(racing_matcher)

    post match_api_v1_transfers_url,
         params: { transaction_id: outflow.id, counterpart_transaction_id: inflow.id },
         headers: api_headers(write_key)

    assert_response :ok
    transfer = Transfer.find(JSON.parse(response.body)["id"])
    assert_equal [ inflow.id, outflow.id ], [ transfer.inflow_transaction_id, transfer.outflow_transaction_id ]
    assert transfer.confirmed?
  end

  test "match returns the same pair linked between the two leg checks" do
    outflow = create_transaction(@account, amount: 70, date: Date.current, name: "Out", kind: "standard")
    inflow = create_transaction(@destination_account, amount: -70, date: Date.current, name: "In", kind: "standard")
    linked = nil
    outflow_checked = false
    after_outflow_lookup = lambda do |*, payload|
      next if outflow_checked || !payload[:sql].include?('"transfers"."outflow_transaction_id" =')
      next unless payload[:binds].first&.value_for_database == outflow.id

      outflow_checked = true
      linked = Transfer.create!(outflow_transaction: outflow, inflow_transaction: inflow, status: "pending")
    end

    ActiveSupport::Notifications.subscribed(after_outflow_lookup, "sql.active_record") do
      post match_api_v1_transfers_url,
           params: { transaction_id: outflow.id, counterpart_transaction_id: inflow.id },
           headers: api_headers(write_key)
    end

    assert linked
    assert_response :ok
    assert_equal linked.id, JSON.parse(response.body)["id"]
    assert linked.reload.confirmed?
  end

  test "destroy unlinks a transfer and rejects the pair by default" do
    outflow, inflow = @transfer.outflow_transaction, @transfer.inflow_transaction

    assert_difference "RejectedTransfer.count", 1 do
      delete api_v1_transfer_url(@transfer), headers: api_headers(write_key)
    end

    assert_response :no_content
    assert_not Transfer.exists?(@transfer.id)
    assert Transaction.exists?(outflow.id)
    assert Transaction.exists?(inflow.id)
    assert RejectedTransfer.exists?(inflow_transaction_id: inflow.id, outflow_transaction_id: outflow.id)
  end

  test "destroy with reject=false only unlinks" do
    assert_no_difference "RejectedTransfer.count" do
      delete api_v1_transfer_url(@transfer, reject: false), headers: api_headers(write_key)
    end

    assert_response :no_content
    assert_not Transfer.exists?(@transfer.id)
  end

  test "destroy with an empty reject value uses the default rejection" do
    outflow, inflow = @transfer.outflow_transaction, @transfer.inflow_transaction

    assert_difference "RejectedTransfer.count", 1 do
      delete api_v1_transfer_url(@transfer, reject: ""), headers: api_headers(write_key)
    end

    assert_response :no_content
    assert_not Transfer.exists?(@transfer.id)
    assert RejectedTransfer.exists?(inflow_transaction_id: inflow.id, outflow_transaction_id: outflow.id)
  end

  test "destroy resyncs the accounts when the transfer had fees" do
    fee = create_transaction(@account, amount: 2, date: Date.parse("2024-01-15"), name: "Transfer fee", kind: "standard")
    fee.update!(transfer_id: @transfer.id)

    # Both legs' accounts; the fee is on the source account.
    Account.any_instance.expects(:sync_later).twice

    delete api_v1_transfer_url(@transfer), headers: api_headers(write_key)

    assert_response :no_content
    assert_not Transaction.exists?(fee.id)
  end

  test "destroy does not resync accounts for a transfer without fees" do
    Account.any_instance.expects(:sync_later).never

    delete api_v1_transfer_url(@transfer), headers: api_headers(write_key)

    assert_response :no_content
  end

  test "destroy returns a validation error when the unlink fails" do
    Transfer.any_instance.stubs(:reject!).raises(ActiveRecord::RecordNotDestroyed.new("Failed to destroy the record"))

    delete api_v1_transfer_url(@transfer), headers: api_headers(write_key)

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
    assert Transfer.exists?(@transfer.id)
  end

  test "destroy returns not found for another family's or a malformed transfer" do
    delete api_v1_transfer_url(@other_transfer), headers: api_headers(write_key)
    assert_response :not_found
    assert Transfer.exists?(@other_transfer.id)

    delete api_v1_transfer_url("not-a-uuid"), headers: api_headers(write_key)
    assert_response :not_found
  end

  private

    def create_transaction(account, amount:, date:, name:, kind: "funds_movement")
      entry = account.entries.create!(
        date: date,
        amount: amount,
        name: name,
        currency: account.currency,
        entryable: Transaction.new(kind: kind)
      )
      entry.entryable
    end

    def write_key
      @write_key ||= ApiKey.create!(
        user: @user,
        name: "Test Write Key",
        scopes: [ "read_write" ],
        source: "mobile",
        display_key: "test_rw_#{SecureRandom.hex(8)}"
      )
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.display_key }
    end
end
