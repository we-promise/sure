# frozen_string_literal: true

require "test_helper"

class Api::V1::ValuationsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @account = @family.accounts.first
    @valuation = @family.entries.valuations.first.entryable

    # Destroy existing active API keys to avoid validation errors
    @user.api_keys.active.destroy_all

    # Create fresh API keys instead of using fixtures to avoid parallel test conflicts (rate limiting in test)
    @api_key = ApiKey.create!(
      user: @user,
      name: "Test Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_rw_#{SecureRandom.hex(8)}"
    )

    @read_only_api_key = ApiKey.create!(
      user: @user,
      name: "Test Read-Only Key",
      scopes: [ "read" ],
      display_key: "test_ro_#{SecureRandom.hex(8)}",
      source: "mobile"  # Use different source to allow multiple keys
    )

    # Clear any existing rate limit data
    Redis.new.del("api_rate_limit:#{@api_key.id}")
    Redis.new.del("api_rate_limit:#{@read_only_api_key.id}")
  end

  # INDEX action tests
  test "should get index with valid API key" do
    get api_v1_valuations_url, headers: api_headers(@api_key)
    assert_response :success

    response_data = JSON.parse(response.body)
    assert response_data.key?("valuations")
    assert response_data.key?("pagination")
    assert response_data["valuations"].is_a?(Array)
    assert response_data["pagination"].key?("page")
    assert response_data["pagination"].key?("per_page")
    assert response_data["pagination"].key?("total_count")
    assert response_data["pagination"].key?("total_pages")
  end

  test "should get index with read-only API key" do
    get api_v1_valuations_url, headers: api_headers(@read_only_api_key)
    assert_response :success
  end

  test "should filter index by account_id" do
    get api_v1_valuations_url,
        params: { account_id: @account.id },
        headers: api_headers(@api_key)
    assert_response :success

    response_data = JSON.parse(response.body)
    response_data["valuations"].each do |valuation|
      assert_equal @account.id, valuation["account"]["id"]
    end
  end

  test "should filter index by date range" do
    entry = @valuation.entry

    get api_v1_valuations_url,
        params: { start_date: entry.date, end_date: entry.date },
        headers: api_headers(@api_key)
    assert_response :success

    response_data = JSON.parse(response.body)
    assert_includes response_data["valuations"].map { |valuation| valuation["id"] }, entry.id
    response_data["valuations"].each do |valuation|
      valuation_date = Date.iso8601(valuation["date"])
      assert_equal entry.date, valuation_date
    end
  end

  test "should reject index with malformed account_id filter" do
    get api_v1_valuations_url,
        params: { account_id: "not-a-uuid" },
        headers: api_headers(@api_key)
    assert_response :unprocessable_entity

    response_data = JSON.parse(response.body)
    assert_equal "validation_failed", response_data["error"]
    assert_equal "account_id must be a valid UUID", response_data["message"]
  end

  # Strict since the move to typed filters: a blank value was ignored.
  # BaseControllerTest pins the date formats.
  test "should reject index with a date or account filter that is not a date or a UUID" do
    {
      start_date: [ "not-a-date", "" ],
      end_date: [ "not-a-date", "" ],
      account_id: [ "", [ @account.id ] ]
    }.each do |key, values|
      values.each do |value|
        get api_v1_valuations_url, params: { key => value }, headers: api_headers(@api_key)

        assert_response :unprocessable_entity, "#{key}=#{value.inspect}"
        assert_equal "validation_failed", JSON.parse(response.body)["error"]
      end
    end

    get api_v1_valuations_url, params: { end_date: "not-a-date" }, headers: api_headers(@api_key)
    assert_equal "end_date must be a date in YYYY-MM-DD format", JSON.parse(response.body)["message"]
  end

  # It used to fall back to 25; the docs and every other endpoint cap at 100.
  test "should cap index per_page at 100" do
    get api_v1_valuations_url, params: { per_page: 500 }, headers: api_headers(@api_key)

    assert_response :success
    assert_equal 100, JSON.parse(response.body)["pagination"]["per_page"]
  end

  test "a member lists valuations only on accounts they can access, filters included" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    key = ApiKey.create!(user: member, name: "Member Read", scopes: [ "read" ], source: "web",
                         display_key: "member_read_#{SecureRandom.hex(8)}")
    private_account = @family.accounts.create!(name: "Admin Private Savings", owner: @user, balance: 0,
                                               currency: "USD", accountable: Depository.new)
    hidden = private_account.entries.create!(name: "Balance", date: 1.day.ago.to_date, amount: 100,
                                             currency: "USD", entryable: Valuation.new(kind: "reconciliation"))

    get api_v1_valuations_url, params: { account_id: private_account.id }, headers: api_headers(key)
    assert_response :success
    assert_empty JSON.parse(response.body)["valuations"]

    get api_v1_valuations_url, params: { per_page: 100 }, headers: api_headers(key)
    ids = JSON.parse(response.body)["valuations"].map { |valuation| valuation["id"] }
    assert_not_includes ids, hidden.id

    private_account.account_shares.create!(user: member, permission: "read_only", include_in_finances: true)

    get api_v1_valuations_url, params: { account_id: private_account.id }, headers: api_headers(key)
    assert_equal [ hidden.id ], JSON.parse(response.body)["valuations"].map { |valuation| valuation["id"] }
  end

  test "should not expose internal index errors" do
    Api::V1::ValuationsController.any_instance.stubs(:safe_page_param).raises(StandardError, "database password leaked")

    get api_v1_valuations_url, headers: api_headers(@api_key)
    assert_response :internal_server_error

    response_data = JSON.parse(response.body)
    assert_equal "internal_server_error", response_data["error"]
    assert_equal "An unexpected error occurred", response_data["message"]
    assert_not_includes response.body, "database password leaked"
  end

  test "should reject index without API key" do
    get api_v1_valuations_url
    assert_response :unauthorized
  end

  # CREATE action tests
  test "should create valuation with valid parameters" do
    valuation_params = {
      valuation: {
        account_id: @account.id,
        amount: 10000.00,
        date: Date.current,
        notes: "Quarterly statement"
      }
    }

    assert_difference("@family.entries.valuations.count", 1) do
      post api_v1_valuations_url,
           params: valuation_params,
           headers: api_headers(@api_key)
    end

    assert_response :created
    response_data = JSON.parse(response.body)
    assert_equal Date.current.to_s, response_data["date"]
    assert_equal @account.id, response_data["account"]["id"]
  end

  test "should neither list nor show a cash anchor" do
    anchor = @account.entries.create!(date: Date.current, name: "Cash", amount: 0, currency: @account.currency,
      entryable: Valuation.new(kind: :cash_anchor))

    get api_v1_valuations_url, params: { account_id: @account.id }, headers: api_headers(@api_key)
    assert_response :success
    assert_not_includes JSON.parse(response.body)["valuations"].map { |valuation| valuation["id"] }, anchor.id

    get api_v1_valuation_url(anchor), headers: api_headers(@api_key)
    assert_response :not_found
  end

  test "should create a valuation beside a cash anchor on the same date" do
    @account.entries.create!(date: Date.current, name: "Cash", amount: 0, currency: @account.currency,
      entryable: Valuation.new(kind: :cash_anchor))

    post api_v1_valuations_url,
         params: { upsert: "true", valuation: { account_id: @account.id, amount: 10000.00, date: Date.current, notes: "Statement" } },
         headers: api_headers(@api_key)

    assert_response :created
    response_data = JSON.parse(response.body)
    assert_equal "reconciliation", response_data["kind"]
    assert_equal "Statement", response_data["notes"]
  end

  test "should upsert valuation for same account and date when requested" do
    existing_entry = @valuation.entry
    valuation_params = {
      upsert: "true",
      valuation: {
        account_id: existing_entry.account.id,
        amount: 12_345.67,
        date: existing_entry.date,
        notes: "API correction"
      }
    }

    assert_no_difference("@family.entries.valuations.count") do
      post api_v1_valuations_url,
           params: valuation_params,
           headers: api_headers(@api_key)
    end

    assert_response :ok
    response_data = JSON.parse(response.body)
    assert_equal existing_entry.id, response_data["id"]
    assert_equal existing_entry.date.to_s, response_data["date"]
    assert_equal "API correction", response_data["notes"]
    assert_equal BigDecimal("12345.67"), existing_entry.reload.amount
  end

  test "should create valuation when upsert is requested without an existing same-date valuation" do
    valuation_date = Date.current + 3.days
    valuation_params = {
      upsert: "true",
      valuation: {
        account_id: @account.id,
        amount: 9876.54,
        date: valuation_date,
        notes: "New API valuation"
      }
    }

    assert_difference("@family.entries.valuations.count", 1) do
      post api_v1_valuations_url,
           params: valuation_params,
           headers: api_headers(@api_key)
    end

    assert_response :created
    response_data = JSON.parse(response.body)
    assert_equal valuation_date.to_s, response_data["date"]
    assert_equal "New API valuation", response_data["notes"]
  end

  test "should accept nested upsert flag for same-date valuation writes" do
    existing_entry = @valuation.entry
    valuation_params = {
      valuation: {
        account_id: existing_entry.account.id,
        amount: 22_222.22,
        date: existing_entry.date,
        notes: "Nested upsert correction",
        upsert: "true"
      }
    }

    assert_no_difference("@family.entries.valuations.count") do
      post api_v1_valuations_url,
           params: valuation_params,
           headers: api_headers(@api_key)
    end

    assert_response :ok
    response_data = JSON.parse(response.body)
    assert_equal existing_entry.id, response_data["id"]
    assert_equal "Nested upsert correction", response_data["notes"]
    assert_equal BigDecimal("22222.22"), existing_entry.reload.amount
  end

  test "upsert accepts true/false/1/0 in any case, top level first" do
    existing_entry = @valuation.entry
    { "TRUE" => :ok, " 1 " => :ok, "false" => :created, "0" => :created }.each do |raw, status|
      post api_v1_valuations_url,
           params: { upsert: raw, valuation: { account_id: existing_entry.account.id, amount: 1000, date: existing_entry.date, upsert: "true" } },
           headers: api_headers(@api_key)

      assert_response status, raw.inspect
    end
  end

  test "a JSON null upsert flag is absent" do
    existing_entry = @valuation.entry

    [ { upsert: nil }, { valuation: { upsert: nil } } ].each do |flag|
      body = flag.deep_merge(valuation: { account_id: existing_entry.account.id, amount: 1000, date: existing_entry.date })

      post api_v1_valuations_url, params: body.to_json, headers: api_headers(@api_key).merge("Content-Type" => "application/json")

      assert_response :created, flag.inspect
    end
  end

  test "an upsert flag other than true/false/1/0 is a 422 and writes nothing" do
    existing_entry = @valuation.entry

    [ { upsert: "yes" }, { upsert: "" }, { valuation: { upsert: "on" } } ].each do |flag|
      body = flag.deep_merge(valuation: { account_id: existing_entry.account.id, amount: 31_337, date: existing_entry.date })

      assert_no_difference [ "Entry.count", "Valuation.count" ] do
        assert_no_changes -> { existing_entry.reload.amount } do
          post api_v1_valuations_url, params: body, headers: api_headers(@api_key)
        end
      end

      assert_response :unprocessable_entity, flag.inspect
      assert_equal "upsert must be true or false", JSON.parse(response.body)["message"]
    end
  end

  test "an invalid upsert flag is a 422 even when the other one is valid" do
    existing_entry = @valuation.entry
    account = existing_entry.account

    [ { upsert: "false", valuation: { upsert: "yes" } }, { upsert: "yes", valuation: { upsert: "true" } } ].each do |flag|
      body = flag.deep_merge(valuation: { account_id: account.id, amount: 31_337, date: existing_entry.date })

      assert_no_difference [ "Entry.count", "Valuation.count" ] do
        assert_no_changes -> { [ existing_entry.reload.amount, account.reload.balance ] } do
          post api_v1_valuations_url, params: body, headers: api_headers(@api_key)
        end
      end

      assert_response :unprocessable_entity, flag.inspect
      assert_equal "upsert must be true or false", JSON.parse(response.body)["message"]
    end
  end

  test "should reject create with read-only API key" do
    valuation_params = {
      valuation: {
        account_id: @account.id,
        amount: 10000.00,
        date: Date.current
      }
    }

    post api_v1_valuations_url,
         params: valuation_params,
         headers: api_headers(@read_only_api_key)
    assert_response :forbidden
  end

  test "should reject create with invalid account_id" do
    valuation_params = {
      valuation: {
        account_id: 999999,
        amount: 10000.00,
        date: Date.current
      }
    }

    post api_v1_valuations_url,
         params: valuation_params,
         headers: api_headers(@api_key)
    assert_response :not_found
  end

  test "should reject create with invalid parameters" do
    valuation_params = {
      valuation: {
        # Missing required fields
        account_id: @account.id
      }
    }

    post api_v1_valuations_url,
         params: valuation_params,
         headers: api_headers(@api_key)
    assert_response :unprocessable_entity
  end

  test "should reject create without API key" do
    post api_v1_valuations_url, params: { valuation: { account_id: @account.id } }
    assert_response :unauthorized
  end

  # UPDATE action tests
  test "should update valuation with valid parameters" do
    entry = @valuation.entry
    update_params = {
      valuation: {
        amount: 15000.00,
        date: Date.current
      }
    }

    put api_v1_valuation_url(entry),
        params: update_params,
        headers: api_headers(@api_key)
    assert_response :success

    response_data = JSON.parse(response.body)
    assert_equal Date.current.to_s, response_data["date"]
  end

  test "should update valuation notes only" do
    entry = @valuation.entry
    update_params = {
      valuation: {
        notes: "Updated notes"
      }
    }

    put api_v1_valuation_url(entry),
        params: update_params,
        headers: api_headers(@api_key)
    assert_response :success

    response_data = JSON.parse(response.body)
    assert_equal "Updated notes", response_data["notes"]
  end

  test "should reject update with read-only API key" do
    entry = @valuation.entry
    update_params = {
      valuation: {
        amount: 15000.00
      }
    }

    put api_v1_valuation_url(entry),
        params: update_params,
        headers: api_headers(@read_only_api_key)
    assert_response :forbidden
  end

  test "should reject update for non-existent valuation" do
    put api_v1_valuation_url(999999),
        params: { valuation: { amount: 15000.00 } },
        headers: api_headers(@api_key)
    assert_response :not_found
  end

  test "should reject update without API key" do
    entry = @valuation.entry
    put api_v1_valuation_url(entry), params: { valuation: { amount: 15000.00 } }
    assert_response :unauthorized
  end

  # JSON structure tests
  test "valuation JSON should have expected structure" do
    # Create a new valuation to test the structure
    entry = @account.entries.create!(
      name: Valuation.build_reconciliation_name(@account.accountable_type),
      date: Date.current,
      amount: 10000,
      currency: @account.currency,
      entryable: Valuation.new(kind: :reconciliation)
    )

    get api_v1_valuation_url(entry), headers: api_headers(@api_key)
    assert_response :success

    valuation_data = JSON.parse(response.body)

    # Basic fields
    assert_equal entry.id, valuation_data["id"]
    assert valuation_data.key?("id")
    assert valuation_data.key?("date")
    assert valuation_data.key?("amount")
    assert valuation_data.key?("currency")
    assert valuation_data.key?("kind")
    assert valuation_data.key?("created_at")
    assert valuation_data.key?("updated_at")

    # Account information
    assert valuation_data.key?("account")
    assert valuation_data["account"].key?("id")
    assert valuation_data["account"].key?("name")
    assert valuation_data["account"].key?("account_type")

    # Optional fields should be present (even if nil)
    assert valuation_data.key?("notes")
  end

  test "a member cannot read, change or add valuations on accounts they cannot reach" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    key = ApiKey.create!(user: member, name: "Member RW", scopes: [ "read_write" ], source: "web",
                         display_key: "test_member_#{SecureRandom.hex(8)}")

    private_account = @family.accounts.create!(name: "Admin Private Savings", owner: @user, balance: 0,
                                               currency: "USD", accountable: Depository.new)
    read_only = @family.accounts.create!(name: "Admin Read-only Savings", owner: @user, balance: 0,
                                         currency: "USD", accountable: Depository.new)
    read_only.account_shares.create!(user: member, permission: "read_only", include_in_finances: true)
    hidden = private_account.entries.create!(name: "Balance", date: 1.day.ago.to_date, amount: 100,
                                             currency: "USD", entryable: Valuation.new(kind: "reconciliation"))
    shared = read_only.entries.create!(name: "Balance", date: 1.day.ago.to_date, amount: 100,
                                       currency: "USD", entryable: Valuation.new(kind: "reconciliation"))
    headers = api_headers(key)

    get "/api/v1/valuations/#{hidden.id}", headers: headers
    assert_response :not_found

    get "/api/v1/valuations/#{shared.id}", headers: headers
    assert_response :success, "the read-only share must still be readable, or this proves nothing"

    # Visible but not writable: 403, the caller can already read it.
    patch "/api/v1/valuations/#{shared.id}", params: { valuation: { amount: 999 } }, headers: headers
    assert_response :forbidden
    assert_equal "You do not have permission to change this valuation", JSON.parse(response.body)["message"]
    assert_equal 100, shared.reload.amount

    # Not visible at all: 404, existence is not revealed.
    patch "/api/v1/valuations/#{hidden.id}", params: { valuation: { amount: 999 } }, headers: headers
    assert_response :not_found
    assert_equal 100, hidden.reload.amount

    post "/api/v1/valuations", params: { valuation: { account_id: read_only.id, amount: 5, date: Date.current } }, headers: headers
    assert_response :not_found
  end

  test "a full_control member can change a valuation on a shared account" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    key = ApiKey.create!(user: member, name: "Member RW", scopes: [ "read_write" ], source: "web",
                         display_key: "test_member_#{SecureRandom.hex(8)}")

    shared_account = @family.accounts.create!(name: "Admin Shared Savings", owner: @user, balance: 0,
                                              currency: "USD", accountable: Depository.new)
    shared_account.account_shares.create!(user: member, permission: "full_control", include_in_finances: true)
    entry = shared_account.entries.create!(name: "Balance", date: 1.day.ago.to_date, amount: 100,
                                           currency: "USD", entryable: Valuation.new(kind: "reconciliation"))

    patch "/api/v1/valuations/#{entry.id}", params: { valuation: { amount: 250, date: entry.date } }, headers: api_headers(key)

    assert_response :success
    assert_equal 250, entry.reload.amount
  end

  private

    def api_headers(api_key)
      { "X-Api-Key" => api_key.plain_key }
    end
end
