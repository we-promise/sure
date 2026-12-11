# frozen_string_literal: true

require "test_helper"

class Api::V1::AccountsControllerTest < ActionDispatch::IntegrationTest
  setup do
    ApiRateLimiter.stubs(:limit).returns(nil) # the field matrix sends hundreds of requests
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

  test "create requires authentication" do
    post "/api/v1/accounts", params: { account: { name: "X", accountable_type: "Depository", balance: 1 } }
    assert_response :unauthorized
  end

  test "create is forbidden for a read-only key" do
    assert_no_difference "Account.count" do
      post_account({ name: "X", accountable_type: "Depository", balance: 1 }, key: @api_key)
    end

    assert_response :forbidden
    assert_equal "insufficient_scope", JSON.parse(response.body)["error"]
  end

  test "create does not let a guest create accounts" do
    @user.update!(role: :guest)

    assert_no_difference "Account.count" do
      post_account({ name: "Guest account", accountable_type: "Depository", balance: 1 })
    end

    assert_response :forbidden
  end

  test "create makes a depository account owned by the key's user" do
    assert_difference -> { @user.family.accounts.count }, 1 do
      post_account({ name: "API Chequing", accountable_type: "depository", balance: "1250.50", currency: "CAD" })
    end

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal "API Chequing", body["name"]
    assert_equal "depository", body["account_type"]
    assert_equal "CAD", body["currency"]
    assert_equal 125_050, body["balance_cents"]

    account = @user.family.accounts.find(body["id"])
    assert_equal @user, account.owner
  end

  test "create accepts a zero balance" do
    post_account({ name: "Empty", accountable_type: "Depository", balance: "0" })

    assert_response :created
    assert_equal 0, JSON.parse(response.body)["balance_cents"]
  end

  test "create defaults the currency to the family currency" do
    post_account({ name: "Default Currency", accountable_type: "CreditCard", balance: 100 })

    assert_response :created
    assert_equal @user.family.currency, JSON.parse(response.body)["currency"]
    assert_equal "credit_card", JSON.parse(response.body)["account_type"]
  end

  test "create normalizes the currency code" do
    post_account({ name: "Euro account", accountable_type: "Depository", balance: 1, currency: "eur" })

    assert_response :created
    assert_equal "EUR", JSON.parse(response.body)["currency"]
  end

  test "create makes a loan with its terms and current balance" do
    post_account({
      name: "Car Lease",
      accountable_type: "Loan",
      balance: "48000.00",
      accountable_attributes: { initial_balance: "51000.00", start_date: "2026-06-03", interest_rate: "6.5", rate_type: "fixed", term_months: 36 }
    })

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal "loan", body["account_type"]
    assert_equal "liability", body["classification"]
    assert_equal 4_800_000, body["balance_cents"]

    loan = @user.family.accounts.find(body["id"]).accountable
    assert_equal Date.new(2026, 6, 3), loan.start_date
    assert_equal 36, loan.term_months
    assert_in_delta 6.5, loan.interest_rate.to_f, 0.001
  end

  test "create keeps the entered balance for a loan that started earlier even after the initial sync" do
    perform_enqueued_jobs do
      post_account(loan_params(start_date: 1.year.ago.to_date.iso8601))
    end

    assert_response :created
    assert_equal 40_000, @user.family.accounts.find(JSON.parse(response.body)["id"]).reload.balance
  end

  test "create rejects a loan whose balance would be replaced by initial_balance on its start date" do
    assert_account_rejected(loan_params(start_date: Date.current.iso8601))
    assert_match(/initial_balance/, JSON.parse(response.body)["message"])
  end

  test "create accepts a loan starting today when balance equals initial_balance" do
    post_account(loan_params(balance: "50000", start_date: Date.current.iso8601))

    assert_response :created
    assert_equal 5_000_000, JSON.parse(response.body)["balance_cents"]
  end

  test "create keeps the property details the web form accepts" do
    post_account({
      name: "Cottage",
      accountable_type: "Property",
      balance: "350000",
      accountable_attributes: { year_built: 1987, area_value: 1450, area_unit: "sqft", cost_tag_id: tags(:one).id }
    })

    assert_response :created
    property = @user.family.accounts.find(JSON.parse(response.body)["id"]).accountable
    assert_equal 1987, property.year_built
    assert_equal 1450, property.area_value
    assert_equal "sqft", property.area_unit
    assert_equal tags(:one).id, property.cost_tag_id
    assert property.user_set_area?, "an area typed in by the client must survive a later valuation refresh"
  end

  test "create rejects an unknown accountable type" do
    assert_account_rejected({ name: "Bad", accountable_type: "Spaceship", balance: 1 })
  end

  test "create requires a name and a balance" do
    assert_account_rejected({ accountable_type: "Depository", balance: 1 })
    assert_account_rejected({ name: "No balance", accountable_type: "Depository" })
  end

  test "create rejects balances that are not finite numbers in the stored range" do
    [ "1,250.50", "abc", "12abc", "Infinity", "NaN", "1e400", "1000000000000000" ].each do |balance|
      assert_account_rejected({ name: "Bad balance", accountable_type: "Depository", balance: balance }, "balance #{balance.inspect}")
    end
  end

  test "create rejects an unsupported currency before persisting anything" do
    assert_no_difference "Entry.count" do
      assert_account_rejected({ name: "Mystery money", accountable_type: "Depository", balance: 1, currency: "ZZZ" })
    end
  end

  test "create rejects a property cost tag from another family" do
    foreign_tag = families(:empty).tags.create!(name: "Not yours")

    assert_account_rejected({
      name: "Cottage", accountable_type: "Property", balance: "1", accountable_attributes: { cost_tag_id: foreign_tag.id }
    })
  end

  test "create answers a missing account with 400 and a wrong-typed account with 422" do
    post "/api/v1/accounts", params: {}, headers: api_headers(write_api_key), as: :json
    assert_response :bad_request

    [ "", {}, nil ].each do |account|
      post "/api/v1/accounts", params: { account: account }, headers: api_headers(write_api_key), as: :json
      assert_response :bad_request, "account #{account.inspect}"
    end

    [ "foo", [ 1 ], [] ].each do |account|
      assert_no_difference "Account.count" do
        post "/api/v1/accounts", params: { account: account }, headers: api_headers(write_api_key), as: :json
      end
      assert_response :unprocessable_entity, "account #{account.inspect}"
    end
  end

  test "create ignores an accountable id instead of failing to find it" do
    supplied_id = SecureRandom.uuid
    post_account(loan_params(id: supplied_id, initial_balance: "40000"))

    assert_response :created
    assert_not_equal supplied_id, @user.family.accounts.find(JSON.parse(response.body)["id"]).accountable_id
  end

  test "create rejects a subtype the account type does not have" do
    assert_account_rejected({ name: "Odd", accountable_type: "Depository", balance: 1, subtype: "bogus" })

    post_account({ name: "Savings", accountable_type: "Depository", balance: 1, subtype: "savings" })
    assert_response :created
  end

  test "create rejects an opening_balance_date in the future" do
    assert_account_rejected({ name: "Future", accountable_type: "Depository", balance: 1, opening_balance_date: 1.day.from_now.to_date.iso8601 })
  end

  test "create reports a loan start_date in the future as a start_date problem" do
    assert_account_rejected(loan_params(start_date: 3.days.from_now.to_date.iso8601))
    assert_no_match(/opening date is today/, JSON.parse(response.body)["message"])
  end

  test "create reports model validation errors as 422" do
    assert_account_rejected(loan_params(start_date: 1.year.from_now.to_date.iso8601, initial_balance: nil))
  end

  # Values no column of that type can hold, one for each way a request goes
  # wrong: not a single value (an array, which `permit` would drop), a value of
  # another type (which ActiveRecord would convert) and text that is almost
  # right. They are sent as JSON for every field the endpoint reads, taken from
  # the controller's own lists, so a field added later is covered here too.
  WRONG_SHAPES = {
    string: [ [ "x" ], true, 12345 ],
    integer: [ [ 1 ], false, "12abc", 1.5, "1e1000000000" ],
    decimal: [ [ 1 ], false, "12abc", "NaN", "1e-1000000000", "1e1000000000", "1e-99999999999999999999" ],
    date: [ "2026-13-45", "2026-6-3", 20260603, [ "2026-01-01" ] ],
    boolean: [ "banana", 2, [ true ] ],
    uuid: [ [ "x" ], 5, "not-a-uuid" ]
  }.freeze

  test "create refuses wrong shaped values in every account field" do
    plain = plain_account("Depository")

    Api::V1::AccountsController::ACCOUNT_FIELDS.each do |field|
      assert_wrong_shapes_rejected(Account, field, field) { |bad| plain.merge(field => bad) }
    end
  end

  Accountable::TYPES.each do |type|
    fields = "#{type.pluralize}Controller".constantize.permitted_accountable_attributes.grep(Symbol) -
             Api::V1::AccountsController::UPDATE_ONLY_FIELDS
    next if fields.empty?

    test "create refuses wrong shaped values in every #{type} field" do
      plain = plain_account(type)

      fields.each do |field|
        assert_wrong_shapes_rejected(type.constantize, field, "#{type} #{field}") do |bad|
          plain.merge(accountable_attributes: plain[:accountable_attributes].merge(field => bad))
        end
      end
    end
  end

  test "create refuses an accountable_attributes or accountable_type that is not the right kind of value" do
    [ [ 1 ], [], "x", true ].each do |bad|
      assert_account_rejected(plain_account("Depository").merge(accountable_attributes: bad), bad.inspect, field: :accountable_attributes, as: :json)
    end
    [ [ "Loan" ], { "a" => 1 }, true, 5 ].each do |bad|
      assert_account_rejected(plain_account("Depository").merge(accountable_type: bad), bad.inspect, field: :accountable_type, as: :json)
    end
  end

  test "create takes a loan's rate_changes only as a list of objects with plain values" do
    loan = plain_account("Loan")
    loan[:accountable_attributes][:rate_type] = "variable"

    [ "oops", { "a" => 1 }, [ [ 1 ] ], [ "2025-06-01" ], [ { "effective_date" => [ "2025-06-01" ], "rate" => "6" } ] ].each do |bad|
      assert_account_rejected(loan.merge(accountable_attributes: loan[:accountable_attributes].merge(rate_changes: bad)), bad.inspect, field: :rate_changes, as: :json)
    end

    good = [ { "effective_date" => "2025-06-01", "rate" => "6.5" } ]
    post_account(loan.merge(accountable_attributes: loan[:accountable_attributes].merge(rate_changes: good)), as: :json)
    assert_response :created
  end

  test "create refuses values that the models only understand a few of" do
    { "Loan" => %i[rate_type insurance_rate_type day_count_convention], "Property" => %i[area_unit],
      "Vehicle" => %i[mileage_unit], "Crypto" => %i[tax_treatment] }.each do |type, fields|
      fields.each do |field|
        plain = plain_account(type)
        assert_no_difference "Account.count" do
          post_account(plain.merge(accountable_attributes: plain[:accountable_attributes].merge(field => "bogus")), as: :json)
        end
        assert_response :unprocessable_entity, "#{type} #{field}"
      end
    end
  end

  test "create checks the subtype sent on the account and the one sent inside accountable_attributes" do
    cottage = { name: "Cottage", accountable_type: "Property", balance: 1 }

    assert_account_rejected(cottage.merge(subtype: "single_family_home", accountable_attributes: { subtype: "bogus" }), "the second one would replace the first")
    assert_account_rejected(cottage.merge(subtype: "single_family_home", accountable_attributes: { subtype: "condominium" }), "two valid subtypes that disagree")
    assert_account_rejected({ name: "Car", accountable_type: "Vehicle", balance: 1, subtype: "sedan" }, "Vehicle has no subtypes")

    post_account(cottage.merge(subtype: "condominium", accountable_attributes: { subtype: "condominium" }))
    assert_response :created
    post_account(cottage.merge(accountable_attributes: { subtype: "townhouse" }))
    assert_response :created
  end

  test "create accepts JSON numbers, zero and booleans" do
    post_account({
      name: "Typed", accountable_type: "Loan", balance: 100.5, exclude_from_reports: true,
      accountable_attributes: { initial_balance: 100.5, term_months: 12, interest_rate: 0, rate_type: "fixed", principal_only_transfers: false }
    }, as: :json)

    assert_response :created
    account = @user.family.accounts.find(JSON.parse(response.body)["id"])
    assert_equal BigDecimal("100.5"), account.balance
    assert account.exclude_from_reports
    assert_equal 0, account.accountable.interest_rate
    assert_equal false, account.accountable.principal_only_transfers
  end

  test "create refuses numbers that Ruby would read differently from how they look" do
    [ "1_000", "1__0", "0x10", "1e", ".", "--1", "1 000" ].each do |balance|
      assert_account_rejected({ name: "Odd", accountable_type: "Depository", balance: balance }, "balance #{balance.inspect}", field: :balance)
    end
    assert_account_rejected(loan_params(term_months: "1_2"), field: :term_months)
  end

  test "create refuses a number with more decimal places than its column keeps instead of rounding it" do
    [ "1.123456789", 0.00001 ].each do |balance|
      assert_account_rejected({ name: "Odd", accountable_type: "Depository", balance: balance }, "balance #{balance.inspect}", field: :balance, as: :json)
    end
    assert_account_rejected(loan_params(interest_rate: "5.1234"), field: :interest_rate)
  end

  test "create accepts the usual ways to write a number or a flag" do
    post_account({
      name: "Forms", accountable_type: "Loan", balance: " 100.1234 ", exclude_from_reports: "True",
      accountable_attributes: { initial_balance: "100.1234", term_months: 12.0, interest_rate: "5.125", rate_type: "fixed", principal_only_transfers: 0 }
    }, as: :json)

    assert_response :created
    account = @user.family.accounts.find(JSON.parse(response.body)["id"])
    assert_equal BigDecimal("100.1234"), account.balance
    assert account.exclude_from_reports
    assert_equal 12, account.accountable.term_months
    assert_equal false, account.accountable.principal_only_transfers
  end

  test "create accepts the update-only vehicle fields when they are null or empty" do
    post_account({ name: "Car", accountable_type: "Vehicle", balance: 1, accountable_attributes: { purchase_date: nil, initial_balance_shown: "" } }, as: :json)

    assert_response :created
  end

  test "create refuses the vehicle fields that only mean something when updating" do
    %i[purchase_date initial_balance_shown].each do |field|
      assert_account_rejected(
        { name: "Car", accountable_type: "Vehicle", balance: 1, accountable_attributes: { field => "2020-01-01" } },
        field.to_s, field: field, as: :json
      )
    end
  end

  test "create checks every row of rate_changes" do
    loan = plain_account("Loan")
    loan[:accountable_attributes][:rate_type] = "variable"
    rows = [
      [ { "effective_date" => "2025-06-01", "rate" => "6", "pct" => "1" } ],
      [ { "date" => "2025-06-01", "pct" => "6" } ],
      [ { "effective_date" => "", "rate" => "" } ],
      [ { "effective_date" => 20250601, "rate" => 6 } ],
      [ { "effective_date" => "20250601", "rate" => 6 } ],
      [ { "effective_date" => "2025-06-01", "rate" => "6_0" } ],
      [ { "effective_date" => "2025-06-01", "rate" => "1e-1000000000" } ],
      [ { "effective_date" => "2025-06-01", "rate" => "1e-99999999999999999999" } ],
      [ { "effective_date" => "2025-06-01", "rate" => "6" }, { "effective_date" => "2025-06-01", "rate" => "7" } ]
    ]

    rows.each do |bad|
      assert_account_rejected(loan.merge(accountable_attributes: loan[:accountable_attributes].merge(rate_changes: bad)), bad.inspect, field: :rate_changes, as: :json)
    end
  end

  test "create refuses rate_changes on a loan that does not have a variable rate" do
    loan = plain_account("Loan")
    loan[:accountable_attributes][:rate_changes] = [ { "effective_date" => "2025-06-01", "rate" => "6" } ]

    assert_account_rejected(loan, field: :rate_changes, as: :json)
  end

  test "create answers 201 for an account that is committed even when scheduling its first sync fails" do
    Account.any_instance.stubs(:sync_later).raises(StandardError, "queue is down")

    assert_difference "Account.count", 1 do
      post_account({ name: "Queue down", accountable_type: "Depository", balance: 10 })
    end

    assert_response :created
    assert DebugLogEntry.exists?(category: "api", level: "error"), "the failure should leave a trace"
  end

  # Jobs are enqueued after commit, so the logo fetch a new institution_domain
  # queues used to fail outside the rescue that keeps a saved account a 201.
  test "create answers 201 for a committed account when its jobs cannot be queued" do
    adapter = AccountLogoFetchJob.queue_adapter
    adapter.stubs(:enqueue).raises(StandardError, "queue is down")
    adapter.stubs(:enqueue_at).raises(StandardError, "queue is down")

    assert_difference "Account.count", 1 do
      post_account({ name: "Queue down", accountable_type: "Depository", balance: 10, institution_domain: "zkb.ch" })
    end

    assert_response :created
    assert_equal 2, DebugLogEntry.where(category: "api", level: "error").count, "the sync and the logo fetch each leave a trace"
  end

  test "create still queues the logo fetch for an institution_domain" do
    AccountLogoFetchJob.expects(:perform_paced).once

    post_account({ name: "With logo", accountable_type: "Depository", balance: 10, institution_domain: "zkb.ch" })

    assert_response :created
  end

  # Ruby's JSON parser would read these as Floats, which keep about 15
  # significant digits, so the body is written out by hand.
  test "create stores a JSON number exactly as it was written" do
    body = %({"account": {"name": "Exact", "accountable_type": "depository", "balance": 10000000000000.0001}})

    post "/api/v1/accounts", params: body, headers: api_headers(write_api_key).merge("Content-Type" => "application/json")

    assert_response :created
    assert_equal BigDecimal("10000000000000.0001"), @user.family.accounts.find(JSON.parse(response.body)["id"]).balance
  end

  test "create reads a JSON body without the account object, every field included" do
    body = %({"name": "Unwrapped", "accountable_type": "loan", "balance": 40000.0001, "opening_balance_date": "2024-03-01",
              "accountable_attributes": {"term_months": 36, "interest_rate": 5, "rate_type": "fixed"}})

    post "/api/v1/accounts", params: body, headers: api_headers(write_api_key).merge("Content-Type" => "application/json")

    assert_response :created
    account = @user.family.accounts.find(JSON.parse(response.body)["id"])
    assert_equal BigDecimal("40000.0001"), account.balance
    assert_equal 36, account.accountable.term_months
    assert_equal Date.new(2024, 3, 1), account.entries.valuations.order(:date).first.date
  end

  test "create refuses a subtype inside accountable_attributes that differs from the account's" do
    assert_account_rejected({ name: "Two subtypes", accountable_type: "Depository", balance: 1, subtype: "checking",
                              accountable_attributes: { subtype: "savings" } }, field: :subtype)
  end

  test "create uses a subtype sent only inside accountable_attributes" do
    post_account({ name: "Nested subtype", accountable_type: "Depository", balance: 1, accountable_attributes: { subtype: "savings" } })

    assert_response :created
    assert_equal "savings", @user.family.accounts.find(JSON.parse(response.body)["id"]).subtype
  end

  test "create refuses accountable_attributes the account type does not take" do
    assert_account_rejected(plain_account("Depository").merge(accountable_attributes: { interest_rate: 5 }), field: :interest_rate)
  end

  test "create applies the web form's bounds" do
    {
      loan_params(term_months: 1201) => :term_months,
      loan_params(term_months: 0) => :term_months,
      loan_params(interest_rate: -1) => :interest_rate,
      loan_params(interest_rate: 101) => :interest_rate,
      { name: "Card", accountable_type: "CreditCard", balance: 1, accountable_attributes: { apr: -1 } } => :apr,
      { name: "Old house", accountable_type: "Property", balance: 1, accountable_attributes: { year_built: 1400 } } => :year_built,
      { name: "New car", accountable_type: "Vehicle", balance: 1, accountable_attributes: { year: Time.current.year + 2 } } => :year
    }.each do |account, field|
      assert_account_rejected(account, field.to_s, field: field)
    end

    post_account(loan_params(term_months: 1200))
    assert_response :created
  end

  test "create refuses a rate change before the opening date of a loan with no start_date" do
    assert_account_rejected(
      loan_params(rate_type: "variable", rate_changes: [ { effective_date: "2024-01-01", rate: "4.5" } ]).merge(opening_balance_date: "2024-01-15"),
      field: :rate_changes
    )
  end

  test "create keeps a loan whose rate changes start on its opening date valid on its next save" do
    post_account(loan_params(rate_type: "variable", rate_changes: [ { effective_date: "2024-01-15", rate: "4.5" } ]).merge(opening_balance_date: "2024-01-15"))

    assert_response :created
    account = @user.family.accounts.find(JSON.parse(response.body)["id"])
    assert account.reload.accountable.valid?, account.accountable.errors.full_messages.to_sentence
    account.update!(name: "Renamed")
  end

  test "create accepts the numbers the format allows, exponents and leading dots included" do
    { "1.5e3" => 1500, ".5" => 0.5, "+7" => 7, "0" => 0, "-3.25" => -3.25 }.each do |written, expected|
      post_account({ name: "Number #{written}", accountable_type: "Depository", balance: written }, as: :json)

      assert_response :created, "balance #{written.inspect}"
      assert_equal BigDecimal(expected.to_s), @user.family.accounts.find(JSON.parse(response.body)["id"]).balance
    end
  end

  test "create refuses a trailing dot and a list of more than 1000 rate_changes rows" do
    assert_account_rejected({ name: "Dot", accountable_type: "Depository", balance: "100." }, field: :balance, as: :json)

    loan = plain_account("Loan")
    loan[:accountable_attributes].merge!(rate_type: "variable", rate_changes: Array.new(1001) { { "effective_date" => "2025-06-01", "rate" => "5" } })
    assert_account_rejected(loan, field: :rate_changes, as: :json)
  end

  test "create accepts a rate_changes rate with more than three decimals" do
    loan = plain_account("Loan")
    loan[:accountable_attributes].merge!(rate_type: "variable", rate_changes: [ { "effective_date" => "2025-06-01", "rate" => "4.1255" } ])

    post_account(loan, as: :json)

    assert_response :created
  end

  test "create treats an empty string for a whole object or list as not sent" do
    post_account({ name: "Empty", accountable_type: "Depository", balance: 1, accountable_attributes: "" }, as: :json)
    assert_response :created

    loan = plain_account("Loan")
    loan[:accountable_attributes].merge!(rate_type: "variable", rate_changes: "")
    post_account(loan, as: :json)
    assert_response :created
  end

  test "create locks the fields the client sent on the account and the loan, and only those" do
    loan = plain_account("Loan")
    loan.merge!(name: "My loan", notes: nil)
    loan[:accountable_attributes].merge!(rate_type: "variable", rate_changes: [ { "effective_date" => "2025-06-01", "rate" => "6" } ])

    post_account(loan, as: :json)

    assert_response :created
    account = @user.family.accounts.find(JSON.parse(response.body)["id"])
    assert account.locked?(:name)
    assert_not account.locked?(:notes)
    assert_not account.locked?(:institution_name)
    assert_not account.locked?(:balance), "the balance is managed by the app"
    assert_not account.locked?(:currency), "a defaulted currency was not sent"
    assert account.accountable.locked?(:variable_rate_schedule)
    assert account.accountable.locked?(:term_months)
    assert_not account.accountable.locked?(:insurance_rate)
  end

  test "create leaves the rate schedule unlocked when no rates were sent" do
    [ nil, [], "" ].each do |rate_changes|
      loan = plain_account("Loan")
      loan[:accountable_attributes].merge!(rate_type: "variable", rate_changes: rate_changes)

      post_account(loan, as: :json)

      assert_response :created
      account = @user.family.accounts.find(JSON.parse(response.body)["id"])
      assert_not account.accountable.locked?(:variable_rate_schedule), "rate_changes #{rate_changes.inspect}"
    end
  end

  test "create locks a subtype that was sent on the account as well as one inside accountable_attributes" do
    post_account({ name: "Condo", accountable_type: "Property", balance: 1, subtype: "condominium" })

    assert_response :created
    assert @user.family.accounts.find(JSON.parse(response.body)["id"]).accountable.locked?(:subtype)
  end

  private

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

    def write_api_key
      @write_api_key ||= ApiKey.create!(
        user: @user,
        name: "Test Write Key",
        scopes: [ "read_write" ],
        source: "mobile",
        display_key: "test_write_#{SecureRandom.hex(8)}"
      )
    end

    def post_account(account, key: write_api_key, **options)
      post "/api/v1/accounts", params: { account: account }, headers: api_headers(key), **options
    end

    # The smallest valid request for an account type.
    def plain_account(type)
      return loan_params if type == "Loan"

      { name: "Plain #{type}", accountable_type: type, balance: "100", accountable_attributes: {} }
    end

    def wrong_shape_kind(model, field)
      type = Api::V1::AccountsController::FIELD_TYPES.fetch(field) { model.type_for_attribute(field.to_s) }.type
      { text: :string, float: :decimal, nil => :string }.fetch(type, type)
    end

    # Pass field: to also check that the error names it.
    def assert_account_rejected(account, message = nil, field: nil, **options)
      assert_no_difference "Account.count" do
        post_account(account, **options)
      end

      assert_response :unprocessable_entity, message
      assert_equal "validation_failed", JSON.parse(response.body)["error"]
      assert_includes JSON.parse(response.body)["message"], field.to_s, message if field
    end

    def assert_wrong_shapes_rejected(model, field, label)
      WRONG_SHAPES.fetch(wrong_shape_kind(model, field)).each do |bad|
        assert_account_rejected(yield(bad), "#{label}=#{bad.inspect}", field: field, as: :json)
      end
    end

    # A 36 month loan with a current balance below its original principal.
    def loan_params(balance: "40000", **loan_attributes)
      {
        name: "Loan",
        accountable_type: "Loan",
        balance: balance,
        accountable_attributes: { initial_balance: "50000", term_months: 36, interest_rate: 5, rate_type: "fixed" }.merge(loan_attributes)
      }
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
