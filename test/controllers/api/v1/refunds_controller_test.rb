# frozen_string_literal: true

require "test_helper"

class Api::V1::RefundsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @user.api_keys.active.destroy_all
    @api_key = create_key(@user, [ "read_write" ])
    @read_only_key = create_key(@user, [ "read" ], source: "mobile")

    @purchase = create_transaction(account: accounts(:credit_card), name: "Zalando", amount: 200, date: 10.days.ago.to_date, category: categories(:food_and_drink)).transaction
    @refund = create_transaction(account: accounts(:depository), name: "Zalando refund", amount: -80, date: 2.days.ago.to_date).transaction
  end

  test "links a refund to its purchase" do
    link_refund
    assert_response :created

    body = JSON.parse(response.body)
    assert_equal @refund.id, body["id"]
    assert_equal @purchase.id, body["refund_of_transaction_id"]
    assert_equal @purchase.category_id, body.dig("category", "id")

    get api_v1_transaction_url(@purchase), headers: api_headers(@read_only_key)
    body = JSON.parse(response.body)
    assert_equal [ @refund.id ], body["refund_transaction_ids"]
    assert_equal "120.0", body["net_cost_decimal"]
    assert_nil body["refund_of_transaction_id"]
  end

  test "an update marks incoming money as a refund with no purchase, and takes the mark off" do
    patch api_v1_transaction_url(@refund), params: { transaction: { refund: true } }, headers: api_headers(@api_key)
    assert_response :success
    assert_equal "refund", @refund.reload.kind
    assert_nil JSON.parse(response.body)["refund_of_transaction_id"]

    patch api_v1_transaction_url(@refund), params: { transaction: { refund: false } }, headers: api_headers(@api_key)
    assert_response :success
    assert_equal "standard", @refund.reload.kind
  end

  test "the refund mark is refused on money going out, and can't be taken off a linked refund" do
    patch api_v1_transaction_url(@purchase), params: { transaction: { refund: true } }, headers: api_headers(@api_key)
    assert_response :unprocessable_entity
    assert_equal "standard", @purchase.reload.kind

    link_refund
    patch api_v1_transaction_url(@refund), params: { transaction: { refund: false } }, headers: api_headers(@api_key)
    assert_response :unprocessable_entity
    assert_equal "refund", @refund.reload.kind

    patch api_v1_transaction_url(@refund), params: { transaction: { refund: "maybe" } }, headers: api_headers(@api_key)
    assert_response :unprocessable_entity
  end

  test "a request that marks a refund and turns it into money going out is refused" do
    link_refund

    [ { nature: "expense" }, { amount: 80 } ].each do |change|
      patch api_v1_transaction_url(@refund), params: { transaction: { refund: true, **change } }, headers: api_headers(@api_key)
      assert_response :unprocessable_entity
      assert_equal "Only money coming in can be a refund", JSON.parse(response.body)["message"]
    end
    assert @refund.reload.linked_refund?
  end

  test "a split takes no refund mark, only its parts count" do
    parts = @refund.entry.split!([ { name: "A", amount: -50 }, { name: "B", amount: -30 } ])

    [ true, false ].each do |mark|
      patch api_v1_transaction_url(@refund), params: { transaction: { refund: mark } }, headers: api_headers(@api_key)
      assert_response :unprocessable_entity
    end
    assert_equal %w[standard standard standard], [ @refund, *parts.map(&:transaction) ].map { |transaction| transaction.reload.kind }
  end

  test "marking refuses a confirmed transfer and clears an untouched suggestion, so the refund can be linked" do
    moved = create_transaction(account: accounts(:credit_card), name: "Moved", amount: 80, date: 2.days.ago.to_date).transaction
    transfer = Transfer.create!(inflow_transaction: @refund, outflow_transaction: moved, status: "confirmed")
    patch api_v1_transaction_url(@refund), params: { transaction: { refund: true } }, headers: api_headers(@api_key)
    assert_response :unprocessable_entity

    transfer.update_columns(status: "pending")
    patch api_v1_transaction_url(@refund), params: { transaction: { refund: true } }, headers: api_headers(@api_key)
    assert_response :success
    assert_not Transfer.exists?(transfer.id)

    link_refund
    assert_response :created
  end

  test "marking needs Preview features and taking the mark off doesn't" do
    @refund.update!(kind: "refund")
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    patch api_v1_transaction_url(@refund), params: { transaction: { refund: true } }, headers: api_headers(@api_key)
    assert_response :forbidden

    patch api_v1_transaction_url(@refund), params: { transaction: { refund: false } }, headers: api_headers(@api_key)
    assert_response :success
    assert_equal "standard", @refund.reload.kind
  end

  test "an unlinked transaction has empty refund fields" do
    get api_v1_transaction_url(@purchase), headers: api_headers(@api_key)

    body = JSON.parse(response.body)
    assert_nil body["refund_of_transaction_id"]
    assert_equal [], body["refund_transaction_ids"]
    assert_nil body["net_cost_decimal"]
  end

  test "a refund that breaks a rule is refused" do
    @refund.entry.update!(amount: -300)

    link_refund

    assert_response :unprocessable_entity
    assert_match "left to refund", JSON.parse(response.body)["message"]
    assert_nil @refund.reload.refund_as_inflow
  end

  test "a refund that is already linked is refused" do
    link_refund
    other = create_transaction(account: accounts(:credit_card), amount: 90, date: 5.days.ago.to_date).transaction

    link_refund(purchase: other)

    assert_response :unprocessable_entity
    assert_equal @purchase, @refund.reload.refund_as_inflow.outflow_transaction
  end

  test "an unknown or malformed purchase is not found, and a missing one is a bad request" do
    [ SecureRandom.uuid, "nope", 7 ].each do |id|
      post api_v1_transaction_refund_url(@refund), params: { refund: { purchase_transaction_id: id } }, headers: api_headers(@api_key), as: :json
      assert_response :not_found
    end

    [ {}, { refund: {} }, { refund: { other: 1 } } ].each do |params|
      post api_v1_transaction_refund_url(@refund), params: params, headers: api_headers(@api_key), as: :json
      assert_response :bad_request
    end

    post api_v1_transaction_refund_url(SecureRandom.uuid), params: { refund: { purchase_transaction_id: @purchase.id } }, headers: api_headers(@api_key), as: :json
    assert_response :not_found
  end

  test "a refund that isn't an object is a bad request" do
    [ "x", [ "x" ], { purchase_transaction_id: [ @purchase.id ] } ].each do |refund|
      post api_v1_transaction_refund_url(@refund), params: { refund: refund }, headers: api_headers(@api_key), as: :json
      assert_response :bad_request
    end
  end

  test "unlinks a refund and doesn't suggest the pair again" do
    link_refund

    delete api_v1_transaction_refund_url(@refund), headers: api_headers(@api_key)

    assert_response :success
    assert_nil JSON.parse(response.body)["refund_of_transaction_id"]
    assert_nil @refund.reload.refund_as_inflow
    assert RejectedRefund.exists?(inflow_transaction_id: @refund.id, outflow_transaction_id: @purchase.id)

    delete api_v1_transaction_refund_url(@refund), headers: api_headers(@api_key)
    assert_response :not_found
  end

  test "a pending suggestion is not a link" do
    Refund.create!(inflow_transaction: @refund, outflow_transaction: @purchase, status: "pending")

    get api_v1_transaction_url(@refund), headers: api_headers(@api_key)
    assert_nil JSON.parse(response.body)["refund_of_transaction_id"]

    delete api_v1_transaction_refund_url(@refund), headers: api_headers(@api_key)
    assert_response :not_found
    assert Refund.pending.exists?(inflow_transaction_id: @refund.id)
  end

  test "linking needs Preview features and unlinking doesn't" do
    link_refund
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    delete api_v1_transaction_refund_url(@refund), headers: api_headers(@api_key)
    assert_response :success

    link_refund
    assert_response :forbidden
    assert_equal "feature_disabled", JSON.parse(response.body)["error"]
  end

  test "a read-only key and a request without a key are refused" do
    link_refund(key: @read_only_key)
    assert_response :forbidden

    post api_v1_transaction_refund_url(@refund), params: { refund: { purchase_transaction_id: @purchase.id } }, as: :json
    assert_response :unauthorized
    assert_nil @refund.reload.refund_as_inflow
  end

  test "both accounts must be writable" do
    share_as_member(accounts(:credit_card), "read_only")
    link_refund
    assert_response :forbidden

    link = Refund.link!(refund: @refund, purchase: @purchase)
    delete api_v1_transaction_refund_url(@refund), headers: api_headers(@api_key)
    assert_response :forbidden
    assert Refund.exists?(link.id)
  end

  test "the other side stays hidden when its account isn't shared with the caller" do
    Refund.link!(refund: @refund, purchase: @purchase)
    share_as_member(accounts(:credit_card), nil)

    get api_v1_transaction_url(@refund), headers: api_headers(@api_key)
    assert_nil JSON.parse(response.body)["refund_of_transaction_id"]

    delete api_v1_transaction_refund_url(@refund), headers: api_headers(@api_key)
    assert_response :not_found

    link_refund
    assert_response :not_found
    assert_equal "Purchase not found", JSON.parse(response.body)["message"]
  end

  test "a purchase with a refund the caller can't see refuses every amount with one answer" do
    hidden = create_transaction(account: accounts(:investment), amount: -150, date: 3.days.ago.to_date)
    Refund.link!(refund: hidden.transaction, purchase: @purchase)
    share_as_member(accounts(:investment), nil)

    answers = [ -1, -50, -80, -500 ].map do |amount|
      @refund.entry.update!(amount: amount)
      link_refund
      assert_response :unprocessable_entity
      response.body
    end

    assert_equal 1, answers.uniq.size
    assert_nil @refund.reload.refund_as_inflow
  end

  private
    def link_refund(purchase: @purchase, key: @api_key)
      post api_v1_transaction_refund_url(@refund), params: { refund: { purchase_transaction_id: purchase.id } }, headers: api_headers(key), as: :json
    end

    # Hands the account to another member, who shares it back at this level or not at all.
    def share_as_member(account, permission)
      account.account_shares.delete_all
      account.update!(owner: users(:family_member))
      account.account_shares.create!(user: @user, permission: permission) if permission
    end

    def create_key(user, scopes, source: "web")
      ApiKey.create!(user: user, name: "Refunds #{source}", scopes: scopes, source: source, display_key: "test_#{SecureRandom.hex(8)}").tap do |key|
        Redis.new.del("api_rate_limit:#{key.id}")
      end
    end
end
