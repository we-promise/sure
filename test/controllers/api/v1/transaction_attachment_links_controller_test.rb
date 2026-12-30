# frozen_string_literal: true

require "test_helper"

class Api::V1::TransactionAttachmentLinksControllerTest < ActionDispatch::IntegrationTest
  setup do
    @transaction = transactions(:one)
    @url = api_v1_transaction_attachment_links_path(@transaction)
    @headers = api_headers(key_for(users(:family_admin)))
    @address = "https://docs.example.com/documents/42"
  end

  test "attaches a link, returns the same one on retry and shows it on the transaction" do
    2.times do
      post @url, params: { url: @address, title: "Invoice 42" }, headers: @headers, as: :json
      assert_response :ok
    end
    link = @transaction.attachment_links.sole
    expected = { "id" => link.id, "url" => @address, "title" => "Invoice 42" }
    assert_equal expected, response.parsed_body

    get api_v1_transaction_path(@transaction), headers: @headers
    assert_equal [ expected ], response.parsed_body.fetch("attachment_links")

    get api_v1_transactions_path, params: { per_page: 100 }, headers: @headers
    listed = response.parsed_body.fetch("transactions").index_by { |item| item["id"] }
    assert_equal [ expected ], listed.fetch(@transaction.id).fetch("attachment_links")
  end

  test "listing links does not add a query per transaction" do
    queries = capture_sql_queries { get api_v1_transactions_path, params: { per_page: 100 }, headers: @headers }

    assert_equal 1, queries.count { |sql| sql.include?('FROM "transaction_attachment_links"') }
  end

  test "rejects a missing or unsupported address and a full transaction" do
    [ {}, { url: "javascript:alert(1)" }, { url: { a: 1 } }, { url: @address, title: "x" * 256 } ].each do |params|
      post @url, params: params, headers: @headers, as: :json
      assert_response :unprocessable_entity
      assert_equal "validation_failed", response.parsed_body["error"]
    end

    Transaction::AttachmentLink::MAX_PER_TRANSACTION.times { |i| @transaction.attach_link(url: "#{@address}/#{i}") }
    post @url, params: { url: @address }, headers: @headers, as: :json
    assert_response :unprocessable_entity
  end

  test "removes a link once" do
    path = "#{@url}/#{@transaction.attach_link(url: @address).id}"

    delete path, headers: @headers
    assert_response :no_content
    delete path, headers: @headers
    assert_response :not_found
    delete "#{@url}/not-a-uuid", headers: @headers
    assert_response :not_found
  end

  test "does not remove a link through another transaction" do
    other = @transaction.entry.account.entries.create!(name: "Other", amount: 1, currency: "USD", date: Date.current, entryable: Transaction.new)
    link = other.transaction.attach_link(url: @address)

    delete "#{@url}/#{link.id}", headers: @headers
    assert_response :not_found
    assert Transaction::AttachmentLink.exists?(link.id)
  end

  test "requires a key with write scope and access to the account" do
    assert_writes({}, :unauthorized)
    assert_writes(api_headers(key_for(users(:family_admin), "read")), :forbidden)
    assert_writes(api_headers(key_for(users(:empty))), :not_found)

    share = account_shares(:depository_shared_with_member)
    member = api_headers(key_for(users(:family_member)))
    share.update!(permission: "read_only")
    assert_writes(member, :forbidden)

    share.update!(permission: "read_write")
    post @url, params: { url: @address }, headers: member, as: :json
    assert_response :ok
    delete "#{@url}/#{response.parsed_body["id"]}", headers: member
    assert_response :forbidden
  end

  private
    def assert_writes(headers, status)
      post @url, params: { url: @address }, headers: headers, as: :json
      assert_response status
      delete "#{@url}/#{SecureRandom.uuid}", headers: headers
      assert_response status
      assert_empty @transaction.attachment_links
    end

    def capture_sql_queries
      queries = []
      subscriber = ->(*, payload) { queries << payload[:sql] unless payload[:cached] }
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield }
      queries
    end

    def key_for(user, scope = "read_write")
      user.api_keys.active.destroy_all
      ApiKey.create!(user: user, name: "Link key", scopes: [ scope ], display_key: "test_#{SecureRandom.hex(8)}")
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.display_key }
    end
end
