# frozen_string_literal: true

require "test_helper"

class Api::V1::AccountsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin) # dylan_family user
    @other_family_user = users(:family_member)
    @other_family_user.update!(family: families(:empty))

    @user.api_keys.active.destroy_all
    @api_key = ApiKey.create!(
      user: @user,
      name: "Test Read Key",
      scopes: [ "read" ],
      source: "web",
      display_key: "test_read_#{SecureRandom.hex(8)}"
    )

    @other_family_user.api_keys.active.destroy_all
    @other_family_api_key = ApiKey.create!(
      user: @other_family_user,
      name: "Other Family Read Key",
      scopes: [ "read" ],
      source: "web",
      display_key: "other_family_read_#{SecureRandom.hex(8)}"
    )
  end

  test "should require authentication" do
    get "/api/v1/accounts"
    assert_response :unauthorized

    response_body = JSON.parse(response.body)
    assert_equal "unauthorized", response_body["error"]
  end

  test "should require read_accounts scope" do
    api_key_without_read = ApiKey.new(
      user: @user,
      name: "No Read Key",
      scopes: [],
      source: "web",
      display_key: "no_read_#{SecureRandom.hex(8)}"
    )
    # Valid persisted API keys can only be read/read_write; this intentionally
    # bypasses validations to exercise the runtime insufficient-scope guard.
    api_key_without_read.save!(validate: false)

    get "/api/v1/accounts", params: {}, headers: api_headers(api_key_without_read)

    assert_response :forbidden
    response_body = JSON.parse(response.body)
    assert_equal "insufficient_scope", response_body["error"]
  ensure
    api_key_without_read&.destroy
  end

  test "should return user's family accounts successfully" do
    get "/api/v1/accounts", params: {}, headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)

    # Should have accounts array
    assert response_body.key?("accounts")
    assert response_body["accounts"].is_a?(Array)

    # Should have pagination metadata
    assert response_body.key?("pagination")
    assert response_body["pagination"].key?("page")
    assert response_body["pagination"].key?("per_page")
    assert response_body["pagination"].key?("total_count")
    assert response_body["pagination"].key?("total_pages")

    # All accounts should belong to user's family
    response_body["accounts"].each do |account|
      # We'll validate this by checking the user's family has these accounts
      family_account_names = @user.family.accounts.pluck(:name)
      assert_includes family_account_names, account["name"]
    end
  end

  test "should only return active accounts" do
    # Make one account inactive
    inactive_account = accounts(:depository)
    inactive_account.disable!

    get "/api/v1/accounts", params: {}, headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)

    # Should not include the inactive account
    account_names = response_body["accounts"].map { |a| a["name"] }
    assert_not_includes account_names, inactive_account.name
  end

  test "reports the exclusion flag without hiding excluded account identities" do
    account = accounts(:depository)
    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_response :success
    assert_equal false, JSON.parse(response.body).fetch("exclude_from_reports")

    account.update!(exclude_from_reports: true)
    get "/api/v1/accounts", params: { per_page: 100 }, headers: api_headers(@api_key)
    assert_response :success
    row = JSON.parse(response.body).fetch("accounts").find { |item| item["id"] == account.id }
    assert_not_nil row
    assert_equal true, row.fetch("exclude_from_reports")

    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_response :success
    assert_equal true, JSON.parse(response.body).fetch("exclude_from_reports")
  end

  test "should include disabled accounts when requested" do
    inactive_account = accounts(:depository)
    inactive_account.disable!

    get "/api/v1/accounts", params: { include_disabled: true }, headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)

    account = response_body["accounts"].find { |account_data| account_data["id"] == inactive_account.id }
    assert_not_nil account
    assert_equal "disabled", account["status"]
  end

  test "should show active account" do
    account = accounts(:depository)

    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)
    assert_equal account.id, response_body["id"]
    assert_equal account.status, response_body["status"]
    assert_equal account.balance_money.format, response_body["balance"]
    assert_equal money_cents(account.balance_money), response_body["balance_cents"]
    assert_equal account.cash_balance_money.format, response_body["cash_balance"]
    assert_equal money_cents(account.cash_balance_money), response_body["cash_balance_cents"]
    assert_nullable_equal account.subtype, response_body["subtype"]
    assert response_body.key?("institution_name")
    assert response_body.key?("institution_domain")
    assert_nullable_equal account.institution_name, response_body["institution_name"]
    assert_nullable_equal account.institution_domain, response_body["institution_domain"]
    assert_equal account.created_at.iso8601, response_body["created_at"]
    assert_equal account.updated_at.iso8601, response_body["updated_at"]
  end

  test "should return 404 for unknown account on show" do
    get "/api/v1/accounts/#{SecureRandom.uuid}", headers: api_headers(@api_key)

    assert_response :not_found
    response_body = JSON.parse(response.body)
    assert_equal "not_found", response_body["error"]
  end

  test "should return 404 for malformed account id on show" do
    get "/api/v1/accounts/not-a-uuid", headers: api_headers(@api_key)

    assert_response :not_found
    response_body = JSON.parse(response.body)
    assert_equal "not_found", response_body["error"]
    assert_equal "Account not found", response_body["message"]
  end

  test "should require authentication on show" do
    account = accounts(:depository)

    get "/api/v1/accounts/#{account.id}"

    assert_response :unauthorized
    response_body = JSON.parse(response.body)
    assert_equal "unauthorized", response_body["error"]
  end

  test "should require read scope on show" do
    account = accounts(:depository)
    api_key_without_read = ApiKey.new(
      user: @user,
      name: "No Read Show Key",
      scopes: [],
      source: "web",
      display_key: "no_read_show_#{SecureRandom.hex(8)}"
    )
    # Valid persisted API keys can only be read/read_write; this intentionally
    # bypasses validations to exercise the runtime insufficient-scope guard.
    api_key_without_read.save!(validate: false)

    get "/api/v1/accounts/#{account.id}", headers: api_headers(api_key_without_read)

    assert_response :forbidden
    response_body = JSON.parse(response.body)
    assert_equal "insufficient_scope", response_body["error"]
  ensure
    api_key_without_read&.destroy
  end

  test "should hide disabled account by default on show" do
    inactive_account = accounts(:depository)
    inactive_account.disable!

    get "/api/v1/accounts/#{inactive_account.id}", headers: api_headers(@api_key)

    assert_response :not_found
  end

  test "should show disabled account when requested" do
    inactive_account = accounts(:depository)
    inactive_account.disable!

    get "/api/v1/accounts/#{inactive_account.id}",
        params: { include_disabled: true },
        headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)
    assert_equal inactive_account.id, response_body["id"]
    assert_equal "disabled", response_body["status"]
  end

  test "should expose subtype across account types" do
    expected_subtypes = {
      accounts(:depository) => "checking",
      accounts(:credit_card) => "credit_card",
      accounts(:investment) => "brokerage",
      accounts(:loan) => "mortgage",
      accounts(:property) => "single_family_home",
      accounts(:vehicle) => "sedan",
      accounts(:crypto) => "exchange",
      accounts(:other_asset) => "collectible",
      accounts(:other_liability) => "personal_debt"
    }

    expected_subtypes.each { |account, subtype| account.accountable.update!(subtype: subtype) }

    expected_subtypes.each do |account, subtype|
      get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)

      assert_response :success
      assert_equal subtype, JSON.parse(response.body)["subtype"]
    end
  end

  test "should not return other family's accounts" do
    get "/api/v1/accounts", params: {}, headers: api_headers(@other_family_api_key)

    assert_response :success
    response_body = JSON.parse(response.body)

    # Should return empty array since other family has no accounts in fixtures
    assert_equal [], response_body["accounts"]
    assert_equal 0, response_body["pagination"]["total_count"]
  end

  test "should handle pagination parameters" do
    # Test with pagination params
    get "/api/v1/accounts", params: { page: 1, per_page: 2 }, headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)

    # Should respect per_page limit
    assert response_body["accounts"].length <= 2
    assert_equal 1, response_body["pagination"]["page"]
    assert_equal 2, response_body["pagination"]["per_page"]
  end

  test "should return proper account data structure" do
    get "/api/v1/accounts", params: {}, headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)

    # Should have at least one account from fixtures
    assert response_body["accounts"].length > 0

    account = response_body["accounts"].first

    # Check required fields are present
    required_fields = %w[id name balance balance_cents cash_balance cash_balance_cents currency classification account_type]
    required_fields.each do |field|
      assert account.key?(field), "Account should have #{field} field"
    end

    # Check data types
    assert account["id"].is_a?(String), "ID should be string (UUID)"
    assert account["name"].is_a?(String), "Name should be string"
    assert account["balance"].is_a?(String), "Balance should be string (money)"
    assert account["balance_cents"].is_a?(Integer), "Balance cents should be integer"
    assert account["cash_balance_cents"].is_a?(Integer), "Cash balance cents should be integer"
    assert account["currency"].is_a?(String), "Currency should be string"
    assert %w[asset liability].include?(account["classification"]), "Classification should be asset or liability"
  end

  test "should handle invalid pagination parameters gracefully" do
    # Test with invalid page number
    get "/api/v1/accounts", params: { page: -1, per_page: "invalid" }, headers: api_headers(@api_key)

    # Should still return success with default pagination
    assert_response :success
    response_body = JSON.parse(response.body)

    # Should have pagination info (with defaults applied)
    assert response_body.key?("pagination")
    assert response_body["pagination"]["page"] >= 1
    assert response_body["pagination"]["per_page"] > 0
  end

  test "should sort accounts alphabetically" do
    get "/api/v1/accounts", params: {}, headers: api_headers(@api_key)

    assert_response :success
    response_body = JSON.parse(response.body)

    # Should be sorted alphabetically by name
    account_names = response_body["accounts"].map { |a| a["name"] }
    assert_equal account_names.sort, account_names
  end

  test "include_disabled accepts true/false/1/0 in any case" do
    inactive_account = accounts(:depository)
    inactive_account.disable!

    { "TRUE" => true, " 1 " => true, "False" => false, "0" => false }.each do |value, included|
      get "/api/v1/accounts", params: { include_disabled: value, per_page: 100 }, headers: api_headers(@api_key)

      assert_response :success
      ids = JSON.parse(response.body)["accounts"].map { |account| account["id"] }
      assert_equal included, ids.include?(inactive_account.id), "include_disabled=#{value.inspect}"
    end
  end

  # Strict since the move to typed filters: the lenient cast used to read
  # "yes", "on" or "t" as true, and "", "off" or "f" as false.
  test "rejects an include_disabled that is not a boolean" do
    account = accounts(:depository)

    [ "yes", "on", "t", "off", "f", "" ].each do |value|
      get "/api/v1/accounts", params: { include_disabled: value }, headers: api_headers(@api_key)
      assert_invalid_include_disabled value

      get "/api/v1/accounts/#{account.id}", params: { include_disabled: value }, headers: api_headers(@api_key)
      assert_invalid_include_disabled value
    end

    get "/api/v1/accounts", params: { include_disabled: [ "true" ] }, headers: api_headers(@api_key)
    assert_invalid_include_disabled [ "true" ]
  end

  test "lists and shows only the accounts the caller can access, disabled ones included" do
    member = @other_family_user
    member.update!(family: families(:dylan_family)) # setup moved them out
    key = @other_family_api_key
    shared = accounts(:credit_card) # read-only share
    unshared = accounts(:investment)
    shared.disable!
    unshared.disable!

    get "/api/v1/accounts", params: { include_disabled: true, per_page: 100 }, headers: api_headers(key)

    assert_response :success
    ids = JSON.parse(response.body)["accounts"].map { |account| account["id"] }
    assert_includes ids, shared.id
    assert_not_includes ids, unshared.id
    assert ids.all? { |id| Account.accessible_by(member).exists?(id) }

    get "/api/v1/accounts/#{shared.id}", params: { include_disabled: true }, headers: api_headers(key)
    assert_response :success

    get "/api/v1/accounts/#{unshared.id}", params: { include_disabled: true }, headers: api_headers(key)
    assert_response :not_found
  end

  test "a stored logo is exposed by index and show as a versioned API URL" do
    account = accounts(:depository)
    attach_logo(account)
    expected = logo_api_v1_account_url(account, v: account.logo.blob.checksum)

    get "/api/v1/accounts", headers: api_headers(@api_key)
    assert_equal expected, response.parsed_body["accounts"].find { |item| item["id"] == account.id }["logo_url"]

    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_equal expected, response.parsed_body["logo_url"]
  end

  test "logo_url falls back to Brandfetch, and prefers it when chosen over a stored logo" do
    account = accounts(:depository)
    account.update!(institution_domain: nil)
    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_nil response.parsed_body.fetch("logo_url")

    Setting.stubs(:brand_fetch_client_id).returns("client")
    account.update!(institution_domain: "example.com")
    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_equal account.brandfetch_logo_url, response.parsed_body["logo_url"]

    attach_logo(account)
    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_equal logo_api_v1_account_url(account, v: account.logo.blob.checksum), response.parsed_body["logo_url"]

    account.logo_brandfetch!
    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_equal account.brandfetch_logo_url, response.parsed_body["logo_url"]
  end

  test "logo_url skips a stored logo of a type the endpoint refuses" do
    account = accounts(:depository)
    Setting.stubs(:brand_fetch_client_id).returns("client")
    account.update!(institution_domain: "example.com")
    attach_logo(account)
    account.logo.blob.update!(content_type: "image/svg+xml")

    get "/api/v1/accounts/#{account.id}", headers: api_headers(@api_key)
    assert_equal account.brandfetch_logo_url, response.parsed_body["logo_url"]
  end

  test "listing stored logos doesn't query per account" do
    get "/api/v1/accounts", headers: api_headers(@api_key) # warm up
    logos = accounts(:depository, :credit_card, :investment)
    attach_logo(logos.first)
    one = capture_sql_queries { get "/api/v1/accounts", headers: api_headers(@api_key) }.grep(/active_storage/).size
    logos.drop(1).each { |account| attach_logo(account) }
    many = capture_sql_queries { get "/api/v1/accounts", headers: api_headers(@api_key) }.grep(/active_storage/).size

    assert_equal 3, response.parsed_body["accounts"].count { |item| item["logo_url"]&.include?("/logo?v=") }
    assert_equal one, many
  end

  test "serves the stored logo privately" do
    account = accounts(:depository)
    attach_logo(account)

    get logo_api_v1_account_url(account, v: account.logo.blob.checksum), headers: api_headers(@api_key)

    assert_response :success
    assert_equal "image/png", response.media_type
    assert_equal file_fixture("square-placeholder.png").binread, response.body
    assert_includes response.headers["Cache-Control"], "private"
    assert_includes response.headers["Vary"], "X-Api-Key"
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
  end

  test "logo requires authentication and read scope" do
    account = accounts(:depository)
    attach_logo(account)

    get logo_api_v1_account_url(account)
    assert_response :unauthorized

    @api_key.update_column(:scopes, [])
    get logo_api_v1_account_url(account), headers: api_headers(@api_key)
    assert_response :forbidden
  end

  test "logo is limited to the accounts the caller can access" do
    account = accounts(:depository)
    attach_logo(account)

    get logo_api_v1_account_url(account), headers: api_headers(@other_family_api_key)
    assert_response :not_found

    @other_family_user.update!(family: account.family)
    account.account_shares.where(user: @other_family_user).destroy_all
    get logo_api_v1_account_url(account), headers: api_headers(@other_family_api_key)
    assert_response :not_found

    account.account_shares.create!(user: @other_family_user, permission: "read_only")
    get logo_api_v1_account_url(account), headers: api_headers(@other_family_api_key)
    assert_response :success
  end

  test "logo is not found when it is absent, replaced, missing from storage or not a raster image" do
    account = accounts(:depository)
    missing = ->(url) do
      get url, headers: api_headers(@api_key)
      assert_response :not_found
    end

    missing.(logo_api_v1_account_url(account))
    missing.(logo_api_v1_account_url(SecureRandom.uuid))
    missing.(logo_api_v1_account_url("not-a-uuid"))

    attach_logo(account)
    missing.(logo_api_v1_account_url(account, v: "replaced"))

    blob = account.logo.blob
    blob.update!(content_type: "image/svg+xml")
    missing.(logo_api_v1_account_url(account))

    blob.update!(content_type: "image/png")
    blob.service.delete(blob.key)
    missing.(logo_api_v1_account_url(account))
  end

  test "updates an account's name and institution" do
    account = accounts(:depository)

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { name: "Main", institution_name: "ZKB", institution_domain: "https://www.zkb.ch/" } },
          headers: api_headers(read_write_key),
          as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal account.id, body["id"]
    assert_equal "Main", body["name"]
    assert_equal "ZKB", body["institution_name"]
    assert_equal "zkb.ch", body["institution_domain"]

    account.reload
    assert_equal "Main", account.name
    assert_equal "ZKB", account.institution_name
    assert account.locked?(:name), "an API edit must survive provider syncs"
  end

  test "keeps a lock added after the account was loaded" do
    account = accounts(:depository)
    # Stands in for another request committing between the lookup and the save.
    Api::V1::AccountsController.any_instance.stubs(:require_api_account_permission!).with do |loaded|
      Account.find(loaded.id).lock_attr!(:name)
      true
    end.returns(true)

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { institution_name: "ZKB" } },
          headers: api_headers(read_write_key),
          as: :json

    assert_response :success
    account.reload
    assert account.locked?(:name)
    assert account.locked?(:institution_name)
  end

  test "a new institution domain fetches the account's icon" do
    account = accounts(:depository)

    assert_enqueued_with(job: AccountLogoFetchJob) do
      patch "/api/v1/accounts/#{account.id}",
            params: { account: { institution_domain: "zkb.ch" } },
            headers: api_headers(read_write_key),
            as: :json
    end

    assert_response :success
  end

  test "updates exclude_from_reports" do
    account = accounts(:depository)

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { exclude_from_reports: true } },
          headers: api_headers(read_write_key),
          as: :json

    assert_response :success
    assert JSON.parse(response.body)["exclude_from_reports"]
    assert account.reload.exclude_from_reports?
  end

  test "uploads a logo" do
    account = accounts(:depository)

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { logo: fixture_file_upload("square-placeholder.png", "image/png") } },
          headers: api_headers(read_write_key)

    assert_response :success
    account.reload
    assert account.logo.attached?
    assert account.logo_automatic?
  end

  test "an uploaded logo is not replaced by the fetch for a new domain" do
    account = accounts(:depository)

    assert_no_enqueued_jobs only: AccountLogoFetchJob do
      patch "/api/v1/accounts/#{account.id}",
            params: { account: { institution_domain: "zkb.ch", logo: fixture_file_upload("square-placeholder.png", "image/png") } },
            headers: api_headers(read_write_key)
    end

    assert_response :success
    assert account.reload.logo.attached?
  end

  test "rejects a logo that is not an uploaded file" do
    account = accounts(:depository)

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { logo: "https://example.com/logo.png" } },
          headers: api_headers(read_write_key),
          as: :json

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
    assert_not account.reload.logo.attached?
  end

  test "rejects a logo that is not a file even when it is blank" do
    account = accounts(:depository)
    original_name = account.name

    [ nil, false, "" ].each do |value|
      patch "/api/v1/accounts/#{account.id}",
            params: { account: { name: "Main", logo: value } },
            headers: api_headers(read_write_key),
            as: :json

      assert_response :unprocessable_entity, "logo=#{value.inspect}"
      assert_equal "validation_failed", JSON.parse(response.body)["error"]
    end
    assert_equal original_name, account.reload.name
  end

  test "rejects an invalid update without saving any of it" do
    account = accounts(:depository)
    original_name = account.name

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { name: "", institution_name: "ZKB" } },
          headers: api_headers(read_write_key),
          as: :json

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
    account.reload
    assert_equal original_name, account.name
    assert_not_equal "ZKB", account.institution_name
  end

  test "rejects a blank exclude_from_reports" do
    account = accounts(:depository)

    [ nil, "" ].each do |value|
      patch "/api/v1/accounts/#{account.id}",
            params: { account: { exclude_from_reports: value } },
            headers: api_headers(read_write_key),
            as: :json

      assert_response :unprocessable_entity, "exclude_from_reports=#{value.inspect}"
      assert_equal "validation_failed", JSON.parse(response.body)["error"]
    end
    assert_not account.reload.exclude_from_reports?
  end

  test "rejects an exclude_from_reports that is not a boolean" do
    account = accounts(:depository)

    [ "no", "banana", "", "  " ].each do |value|
      patch "/api/v1/accounts/#{account.id}",
            params: { account: { exclude_from_reports: value } },
            headers: api_headers(read_write_key),
            as: :json

      assert_response :unprocessable_entity, "exclude_from_reports=#{value.inspect}"
      assert_equal "validation_failed", JSON.parse(response.body)["error"]
    end
    assert_not account.reload.exclude_from_reports?
  end

  test "rejects a list or object field without saving a rename sent with it" do
    account = accounts(:depository)
    original_name = account.name

    [ :exclude_from_reports, :logo, :institution_name ].product([ [ "false" ], [], { value: false }, {} ]).each do |field, value|
      patch "/api/v1/accounts/#{account.id}",
            params: { account: { name: "Main", field => value } },
            headers: api_headers(read_write_key),
            as: :json

      assert_response :unprocessable_entity, "#{field}=#{value.inspect}"
      assert_equal "validation_failed", JSON.parse(response.body)["error"]
    end
    assert_equal original_name, account.reload.name
  end

  test "reads exclude_from_reports as the boolean it spells" do
    account = accounts(:depository)
    account.update!(exclude_from_reports: true)

    [ "false ", "FALSE", "0", 0 ].each do |value|
      patch "/api/v1/accounts/#{account.id}",
            params: { account: { exclude_from_reports: value } },
            headers: api_headers(read_write_key),
            as: :json

      assert_response :success, "exclude_from_reports=#{value.inspect}"
      assert_not account.reload.exclude_from_reports?, "exclude_from_reports=#{value.inspect}"
      account.update!(exclude_from_reports: true)
    end
  end

  test "rejects an account param that is not an object with editable fields" do
    account = accounts(:depository)

    [ "invalid", [ { name: "Main" } ], { balance: 1 } ].each do |value|
      patch "/api/v1/accounts/#{account.id}",
            params: { account: value },
            headers: api_headers(read_write_key),
            as: :json

      assert_response :bad_request, "account=#{value.inspect}"
    end
    assert_not_equal "Main", account.reload.name
  end

  test "ignores fields the endpoint does not edit" do
    account = accounts(:depository)
    original_balance = account.balance
    original_currency = account.currency

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { name: "Renamed", balance: 1, currency: "EUR" } },
          headers: api_headers(read_write_key),
          as: :json

    assert_response :success
    account.reload
    assert_equal "Renamed", account.name
    assert_equal original_balance, account.balance
    assert_equal original_currency, account.currency
  end

  test "accepts JSON fields without the account wrapper" do
    account = accounts(:depository)

    patch "/api/v1/accounts/#{account.id}",
          params: { name: "Main" },
          headers: api_headers(read_write_key),
          as: :json

    assert_response :success
    assert_equal "Main", account.reload.name
  end

  test "requires the account params in a form body" do
    patch "/api/v1/accounts/#{accounts(:depository).id}",
          params: { name: "Main" },
          headers: api_headers(read_write_key)

    assert_response :bad_request
  end

  test "update requires the read_write scope" do
    account = accounts(:depository)

    patch "/api/v1/accounts/#{account.id}",
          params: { account: { name: "Main" } },
          headers: api_headers(@api_key),
          as: :json

    assert_response :forbidden
    assert_equal "insufficient_scope", JSON.parse(response.body)["error"]
    assert_not_equal "Main", account.reload.name
  end

  test "update requires authentication" do
    patch "/api/v1/accounts/#{accounts(:depository).id}", params: { account: { name: "Main" } }, as: :json

    assert_response :unauthorized
  end

  test "update returns 404 for unknown, malformed and other families' accounts" do
    other_account = families(:empty).accounts.create!(name: "Other", accountable: Depository.new, balance: 0, currency: "USD")

    [ SecureRandom.uuid, "not-a-uuid", other_account.id ].each do |id|
      patch "/api/v1/accounts/#{id}",
            params: { account: { name: "Main" } },
            headers: api_headers(read_write_key),
            as: :json

      assert_response :not_found, "id #{id}"
      assert_equal "not_found", JSON.parse(response.body)["error"]
    end
    assert_equal "Other", other_account.reload.name
  end

  test "update needs write access to the account, not just a share" do
    member = @other_family_user
    member.update!(family: families(:dylan_family)) # setup moved them out
    key = read_write_key(member)

    read_only = accounts(:credit_card)
    patch "/api/v1/accounts/#{read_only.id}",
          params: { account: { name: "Mine now" } },
          headers: api_headers(key),
          as: :json
    assert_response :forbidden
    assert_equal "forbidden", JSON.parse(response.body)["error"]
    assert_not_equal "Mine now", read_only.reload.name

    full_control = accounts(:depository)
    patch "/api/v1/accounts/#{full_control.id}",
          params: { account: { institution_name: "ZKB" } },
          headers: api_headers(key),
          as: :json
    assert_response :success
    assert_equal "ZKB", full_control.reload.institution_name

    unshared = accounts(:investment)
    patch "/api/v1/accounts/#{unshared.id}",
          params: { account: { name: "Mine now" } },
          headers: api_headers(key),
          as: :json
    assert_response :not_found
  end

  private

    def attach_logo(account)
      account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "logo.png", content_type: "image/png")
    end

    def read_write_key(user = @user)
      user.api_keys.active.destroy_all
      ApiKey.create!(
        user: user,
        name: "Test Read Write Key",
        scopes: [ "read_write" ],
        source: "web",
        display_key: "test_rw_#{SecureRandom.hex(8)}"
      )
    end

    def assert_invalid_include_disabled(value)
      assert_response :unprocessable_entity, "include_disabled=#{value.inspect}"
      body = JSON.parse(response.body)
      assert_equal "validation_failed", body["error"]
      assert_equal "include_disabled must be true or false", body["message"]
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.plain_key }
    end

    def money_cents(money)
      (money.amount * money.currency.minor_unit_conversion).round(0).to_i
    end

    def assert_nullable_equal(expected, actual)
      expected.nil? ? assert_nil(actual) : assert_equal(expected, actual)
    end
end
