# frozen_string_literal: true

require "test_helper"

class Api::V1::MerchantsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @other_family_user = users(:empty)

    assert_not_equal @user.family_id, @other_family_user.family_id,
      "Test setup error: @other_family_user must belong to a different family"

    @user.api_keys.active.destroy_all

    @oauth_app = Doorkeeper::Application.create!(
      name: "Test App",
      redirect_uri: "https://example.com/callback",
      scopes: "read"
    )

    @access_token = Doorkeeper::AccessToken.create!(
      application: @oauth_app,
      resource_owner_id: @user.id,
      scopes: "read"
    )

    @merchant = @user.family.merchants.first || @user.family.merchants.create!(
      name: "Test Merchant"
    )
  end

  test "index and show expose nullable and transformed logo URLs with API key auth" do
    key = ApiKey.create!(user: @user, name: "Logo API", scopes: [ "read" ], display_key: "logo_#{SecureRandom.hex(8)}")
    headers = { "X-Api-Key" => key.display_key }
    Setting.stubs(:brand_fetch_client_id).returns("current-client")
    Setting.stubs(:brand_fetch_high_res_logos).returns(false)

    [ nil, "https://images.example.com/logo.png", "https://cdn.brandfetch.io/example.com/icon/fallback/lettermark/w/400/h/400?c=old-client" ].each do |logo|
      @merchant.update_column(:logo_url, logo)
      expected = logo&.sub("w/400/h/400?c=old-client", "w/40/h/40?c=current-client")
      get api_v1_merchant_url(@merchant), headers: headers
      assert_response :success
      expected.nil? ? assert_nil(response.parsed_body.fetch("logo_url")) : assert_equal(expected, response.parsed_body.fetch("logo_url"))
      get api_v1_merchants_url, headers: headers
      assert_response :success
      expected.nil? ? assert_nil(response.parsed_body.find { |item| item["id"] == @merchant.id }.fetch("logo_url")) : assert_equal(expected, response.parsed_body.find { |item| item["id"] == @merchant.id }.fetch("logo_url"))
    end
  end

  test "uploaded merchant logo takes precedence and has an absolute URL" do
    key = ApiKey.create!(user: @user, name: "Logo API", scopes: [ "read" ], display_key: "logo_#{SecureRandom.hex(8)}")
    @merchant.update_column(:logo_url, "https://images.example.com/old.png")
    @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")

    [ api_v1_merchant_url(@merchant), api_v1_merchants_url ].each do |url|
      get url, headers: { "X-Api-Key" => key.display_key }
      assert_response :success
      merchant = response.parsed_body
      merchant = merchant.find { |item| item["id"] == @merchant.id } if merchant.is_a?(Array)
      logo_url = merchant.fetch("logo_url")
      assert_equal logo_api_v1_merchant_url(@merchant, v: @merchant.logo.blob.checksum), logo_url
      anonymous = open_session
      anonymous.get logo_url
      assert_equal 401, anonymous.response.status
      anonymous.get logo_url, headers: { "X-Api-Key" => key.display_key }
      assert_equal 200, anonymous.response.status
      assert_equal "image/webp", anonymous.response.media_type
      assert_equal "WEBP", anonymous.response.body.byteslice(8, 4)
    end
  end

  test "logo enforces auth visibility deletion and content type" do
    key = ApiKey.create!(user: @user, name: "Logo API", scopes: [ "read" ], display_key: "logo_#{SecureRandom.hex(8)}")
    headers = { "X-Api-Key" => key.display_key }
    @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
    url = logo_api_v1_merchant_url(@merchant)
    get url
    assert_response :unauthorized
    get url, headers: headers
    assert_response :success
    assert_equal "image/webp", response.media_type
    assert_equal "WEBP", response.body.byteslice(8, 4)
    assert_includes response.headers["Cache-Control"], "private"
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_includes response.headers["Vary"], "X-Api-Key"

    other = @other_family_user.family.merchants.create!(name: "Private logo")
    other.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
    get logo_api_v1_merchant_url(other), headers: headers
    assert_response :not_found
    get logo_api_v1_merchant_url(SecureRandom.uuid), headers: headers
    assert_response :not_found

    @merchant.logo.blob.update!(content_type: "text/html")
    get url, headers: headers
    assert_response :not_found
    @merchant.logo.detach
    get url, headers: headers
    assert_response :not_found
  end

  test "uploaded logo URL stays stable across refreshes and changes with content" do
    key = ApiKey.create!(user: @user, name: "Logo API", scopes: [ "read" ], display_key: "logo_#{SecureRandom.hex(8)}")
    headers = { "X-Api-Key" => key.display_key }
    @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
    get api_v1_merchant_url(@merchant), headers: headers
    original = response.parsed_body.fetch("logo_url")
    travel 2.hours do
      get api_v1_merchant_url(@merchant), headers: headers
      assert_equal original, response.parsed_body.fetch("logo_url")
      get original, headers: headers
      assert_response :success
    end
    @merchant.logo.blob.update!(checksum: Base64.strict_encode64("changed-content"))
    get api_v1_merchant_url(@merchant), headers: headers
    assert_not_equal original, response.parsed_body.fetch("logo_url")
  end

  test "logo requires read scope and retains normal API rate limiting" do
    key = ApiKey.create!(user: @user, name: "Logo API", scopes: [ "read" ], display_key: "logo_#{SecureRandom.hex(8)}")
    headers = { "X-Api-Key" => key.display_key }
    key.update_column(:scopes, [])
    get logo_api_v1_merchant_url(@merchant), headers: headers
    assert_response :forbidden
    key.update_column(:scopes, [ "read" ])
    ApiRateLimiter.any_instance.stubs(:rate_limit_exceeded?).returns(true)
    get logo_api_v1_merchant_url(@merchant), headers: headers
    assert_response :too_many_requests
  end

  test "provider logo follows account visibility and loses access when sharing is revoked" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    key = ApiKey.create!(user: member, name: "Logo API", scopes: [ "read" ], display_key: "logo_#{SecureRandom.hex(8)}")
    headers = { "X-Api-Key" => key.display_key }
    account = @user.family.accounts.create!(name: "Private", owner: @user, balance: 0, currency: "USD", accountable: Depository.new)
    merchant = ProviderMerchant.create!(name: "Provider", source: "plaid")
    merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
    account.entries.create!(name: "Purchase", date: Date.current, amount: 1, currency: "USD", entryable: Transaction.new(merchant: merchant))
    url = logo_api_v1_merchant_url(merchant)
    get url, headers: headers
    assert_response :not_found
    share = account.account_shares.create!(user: member, permission: "read_only", include_in_finances: true)
    get url, headers: headers
    assert_response :success
    share.destroy!
    get url, headers: headers
    assert_response :not_found
  end

  test "a logo disappearing during serialization remains optional" do
    key = ApiKey.create!(user: @user, name: "Logo API", scopes: [ "read" ], display_key: "logo_#{SecureRandom.hex(8)}")
    @merchant.update_column(:logo_url, nil)
    Merchant.any_instance.stubs(:logo).returns(stub(attached?: true, blob: nil))
    get api_v1_merchant_url(@merchant), headers: { "X-Api-Key" => key.display_key }
    assert_response :success
    assert_nil response.parsed_body.fetch("logo_url")
  end

  # Index action tests
  test "index requires authentication" do
    get api_v1_merchants_url

    assert_response :unauthorized
  end

  test "index returns user's family merchants successfully" do
    get api_v1_merchants_url, headers: auth_headers

    assert_response :success

    merchants = JSON.parse(response.body)
    assert_kind_of Array, merchants
    assert_not_empty merchants

    merchant = merchants.first
    assert merchant.key?("id")
    assert merchant.key?("name")
    assert merchant.key?("created_at")
    assert merchant.key?("updated_at")
  end

  test "index does not return merchants from other families" do
    other_merchant = @other_family_user.family.merchants.create!(name: "Other Merchant")

    get api_v1_merchants_url, headers: auth_headers

    assert_response :success
    merchants = JSON.parse(response.body)
    merchant_ids = merchants.map { |m| m["id"] }

    assert_includes merchant_ids, @merchant.id
    assert_not_includes merchant_ids, other_merchant.id
  end

  # Show action tests
  test "show requires authentication" do
    get api_v1_merchant_url(@merchant)

    assert_response :unauthorized
  end

  test "show returns merchant successfully" do
    get api_v1_merchant_url(@merchant), headers: auth_headers

    assert_response :success

    merchant = JSON.parse(response.body)
    assert_equal @merchant.id, merchant["id"]
    assert_equal @merchant.name, merchant["name"]
  end

  test "show returns 404 for non-existent merchant" do
    get api_v1_merchant_url(id: SecureRandom.uuid), headers: auth_headers

    assert_response :not_found
  end

  test "show returns 404 for merchant from another family" do
    other_merchant = @other_family_user.family.merchants.create!(name: "Other Merchant")

    get api_v1_merchant_url(other_merchant), headers: auth_headers

    assert_response :not_found
  end

  # Create (CSV import) action tests
  test "create requires authentication" do
    post api_v1_merchants_url, params: { file: csv_file("name\nNew Merchant") }

    assert_response :unauthorized
  end

  test "create rejects read-only api key" do
    post api_v1_merchants_url,
      params: { file: csv_file("name\nNew Merchant") },
      headers: api_headers(read_only_api_key)

    assert_response :forbidden
  end

  test "create imports merchants from csv" do
    csv_content = "name,color,website_url\nImported Merchant,#ff0000,https://example.com\nAnother Merchant,,"

    assert_difference "@user.family.merchants.count", 2 do
      post api_v1_merchants_url,
        params: { file: csv_file(csv_content) },
        headers: api_headers(read_write_api_key)
    end

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal 2, body["imported"]
    assert_equal 0, body["skipped"]
    assert_equal 2, body["merchants"].length

    imported = body["merchants"].find { |m| m["name"] == "Imported Merchant" }
    assert imported.present?
    assert imported["id"].present?
    assert_equal "FamilyMerchant", imported["type"]
  end

  test "create skips duplicate merchant names" do
    csv_content = "name\n#{@merchant.name}\nBrand New Merchant"

    assert_difference "@user.family.merchants.count", 1 do
      post api_v1_merchants_url,
        params: { file: csv_file(csv_content) },
        headers: api_headers(read_write_api_key)
    end

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal 1, body["imported"]
    assert_equal 1, body["skipped"]
  end

  test "create returns 422 when file is missing" do
    post api_v1_merchants_url, headers: api_headers(read_write_api_key)

    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_equal "missing_file", body["error"]
  end

  test "create returns 422 when csv is missing name column" do
    csv_content = "color,website_url\n#ff0000,https://example.com"

    post api_v1_merchants_url,
      params: { file: csv_file(csv_content) },
      headers: api_headers(read_write_api_key)

    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_equal "missing_column", body["error"]
  end

  test "create returns 422 for invalid file type" do
    file = Rack::Test::UploadedFile.new(
      StringIO.new("not a csv"),
      "application/pdf",
      true,
      original_filename: "merchants.pdf"
    )

    post api_v1_merchants_url,
      params: { file: file },
      headers: api_headers(read_write_api_key)

    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_equal "invalid_file_type", body["error"]
  end

  # JSON create
  test "create makes one merchant from a json object" do
    assert_difference -> { @user.family.merchants.count }, 1 do
      post api_v1_merchants_url,
        params: { merchant: { name: "Corner Cafe", color: "#4da568", website_url: "cornercafe.example" } },
        headers: api_headers(read_write_api_key),
        as: :json
    end

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal "Corner Cafe", body["name"]
    assert_equal "FamilyMerchant", body["type"]
    assert_equal "#4da568", body["color"]
    assert_equal "cornercafe.example", body["website_url"]
  end

  test "create rejects a duplicate name in json" do
    post api_v1_merchants_url,
      params: { merchant: { name: merchants(:netflix).name } },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_equal "validation_failed", body["error"]
    assert_not_empty body["errors"]
  end

  test "create returns 400 for an empty or malformed merchant object" do
    [ {}, "Corner Cafe" ].each do |merchant|
      post api_v1_merchants_url,
        params: { merchant: merchant },
        headers: api_headers(read_write_api_key),
        as: :json

      assert_response :bad_request
      assert_equal "bad_request", JSON.parse(response.body)["error"]
    end
  end

  test "create without a merchant object or a file still reports missing_file" do
    [ {}, { name: "Bare Name" } ].each do |body|
      assert_no_difference -> { @user.family.merchants.count } do
        post api_v1_merchants_url, params: body, headers: api_headers(read_write_api_key), as: :json
      end

      assert_response :unprocessable_entity
      assert_equal "missing_file", JSON.parse(response.body)["error"]
    end
  end

  test "update requires the merchant object rather than bare attributes" do
    patch api_v1_merchant_url(merchants(:netflix)), params: { name: "Bare" }, headers: api_headers(read_write_api_key), as: :json

    assert_response :bad_request
    assert_equal "Netflix", merchants(:netflix).reload.name
  end

  test "create rejects an invalid color instead of picking a random one" do
    assert_no_difference -> { @user.family.merchants.count } do
      post api_v1_merchants_url,
        params: { merchant: { name: "Colorful", color: "red" } },
        headers: api_headers(read_write_api_key),
        as: :json
    end

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
  end

  test "create assigns a color when none or a blank one is given" do
    post api_v1_merchants_url,
      params: { merchant: { name: "Plain", color: "" } },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :created
    assert_match FamilyMerchant::COLOR_FORMAT, JSON.parse(response.body)["color"]
  end

  test "create with both a file and a merchant object imports the file" do
    post api_v1_merchants_url,
      params: { file: csv_file("name\nFrom CSV"), merchant: { name: "From JSON" } },
      headers: api_headers(read_write_api_key)

    assert_response :created
    assert_equal 1, JSON.parse(response.body)["imported"]
    assert @user.family.merchants.exists?(name: "From CSV")
    assert_not @user.family.merchants.exists?(name: "From JSON")
  end

  test "create rejects json from a read-only key and from guests" do
    post api_v1_merchants_url, params: { merchant: { name: "Nope" } }, headers: api_headers(read_only_api_key), as: :json
    assert_response :forbidden

    post api_v1_merchants_url, params: { merchant: { name: "Nope" } }, headers: api_headers(guest_api_key), as: :json
    assert_response :forbidden
  end

  # Update
  test "update changes a family merchant" do
    merchant = merchants(:netflix)

    patch api_v1_merchant_url(merchant),
      params: { merchant: { name: "Netflix Premium", color: "#6471eb", website_url: "netflix.com" } },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal merchant.id, body["id"]
    assert_equal "Netflix Premium", merchant.reload.name
    assert_equal "#6471eb", merchant.color
    assert_equal "netflix.com", merchant.website_url
  end

  test "update returns 422 for invalid attributes" do
    patch api_v1_merchant_url(merchants(:netflix)),
      params: { merchant: { name: merchants(:amazon).name } },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
  end

  test "update returns 400 without a usable merchant object" do
    [ {}, { merchant: "Netflix" } ].each do |params|
      patch api_v1_merchant_url(merchants(:netflix)), params: params, headers: api_headers(read_write_api_key), as: :json

      assert_response :bad_request
      assert_equal "bad_request", JSON.parse(response.body)["error"]
    end
  end

  test "update rejects an invalid color and keeps the current one" do
    merchant = merchants(:netflix)

    patch api_v1_merchant_url(merchant), params: { merchant: { color: "not-a-color" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :unprocessable_entity
    assert_equal "#fd7f6f", merchant.reload.color
  end

  test "update ignores a blank color" do
    merchant = merchants(:netflix)

    patch api_v1_merchant_url(merchant), params: { merchant: { name: "Netflix", color: "" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :success
    assert_equal "#fd7f6f", merchant.reload.color
  end

  test "update gives the family its own copy when renaming a provider merchant" do
    provider_merchant = provider_merchant_on_family_transaction

    patch api_v1_merchant_url(provider_merchant),
      params: { merchant: { name: "Acme (ours)" } },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "FamilyMerchant", body["type"]
    assert_equal "Acme (ours)", body["name"]
    assert_not_equal provider_merchant.id, body["id"]
    assert_equal body["id"], transactions(:one).reload.merchant_id
    assert_equal "Acme Synced", provider_merchant.reload.name
  end

  test "update gives the family its own copy when changing a provider merchant's website" do
    provider_merchant = provider_merchant_on_family_transaction

    patch api_v1_merchant_url(provider_merchant),
      params: { merchant: { website_url: "acme.example" } },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "FamilyMerchant", body["type"]
    assert_equal "Acme Synced", body["name"]
    assert_equal "acme.example", body["website_url"]
    assert_nil provider_merchant.reload.website_url
  end

  test "update leaves a provider merchant alone when nothing family-visible changes" do
    provider_merchant = provider_merchant_on_family_transaction

    # Like the web UI, a color alone doesn't customize a shared merchant.
    [ { name: provider_merchant.name }, { color: "#4da568" } ].each do |changes|
      patch api_v1_merchant_url(provider_merchant),
        params: { merchant: changes },
        headers: api_headers(read_write_api_key),
        as: :json

      assert_response :success
      body = JSON.parse(response.body)
      assert_equal provider_merchant.id, body["id"]
      assert_equal "ProviderMerchant", body["type"]
      assert_equal provider_merchant.id, transactions(:one).reload.merchant_id
    end
  end

  test "writes can't reach provider merchants the user can't see" do
    only_other_family = ProviderMerchant.create!(name: "Elsewhere", source: "plaid")
    other_account = @other_family_user.family.accounts.create!(
      name: "Other Checking", balance: 0, currency: "USD", accountable: Depository.new
    )
    create_transaction(account: other_account, merchant: only_other_family)

    in_unshared_account = ProviderMerchant.create!(name: "Admin Only", source: "plaid")
    create_transaction(account: accounts(:investment), merchant: in_unshared_account)
    member_key = ApiKey.create!(
      user: users(:family_member), name: "Member Key", key: ApiKey.generate_secure_key, scopes: %w[read_write], source: "web"
    )

    [ [ only_other_family, read_write_api_key ], [ in_unshared_account, member_key ] ].each do |merchant, key|
      patch api_v1_merchant_url(merchant), params: { merchant: { name: "Taken" } }, headers: api_headers(key), as: :json
      assert_response :not_found

      delete api_v1_merchant_url(merchant), headers: api_headers(key)
      assert_response :not_found

      post merge_api_v1_merchants_url,
        params: { target_id: merchant.id, source_ids: [ merchants(:netflix).id ] },
        headers: api_headers(key),
        as: :json
      assert_response :not_found
    end
  end

  test "update returns 404 for another family's merchant" do
    other = @other_family_user.family.merchants.create!(name: "Other Merchant")

    patch api_v1_merchant_url(other), params: { merchant: { name: "Mine now" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :not_found
    assert_equal "Other Merchant", other.reload.name
  end

  test "update requires a writable key and a non-guest user" do
    patch api_v1_merchant_url(merchants(:netflix)), params: { merchant: { name: "X" } }, as: :json
    assert_response :unauthorized

    patch api_v1_merchant_url(merchants(:netflix)), params: { merchant: { name: "X" } }, headers: api_headers(read_only_api_key), as: :json
    assert_response :forbidden

    patch api_v1_merchant_url(merchants(:netflix)), params: { merchant: { name: "X" } }, headers: api_headers(guest_api_key), as: :json
    assert_response :forbidden

    assert_equal "Netflix", merchants(:netflix).reload.name
  end

  # Destroy
  test "destroy deletes a family merchant and clears it from transactions" do
    merchant = merchants(:amazon)
    assert_equal merchant.id, transactions(:one).merchant_id

    delete api_v1_merchant_url(merchant), headers: api_headers(read_write_api_key)

    assert_response :no_content
    assert_not Merchant.exists?(merchant.id)
    assert_nil transactions(:one).reload.merchant_id
  end

  test "destroy only unlinks a provider merchant" do
    provider_merchant = provider_merchant_on_family_transaction

    delete api_v1_merchant_url(provider_merchant), headers: api_headers(read_write_api_key)

    assert_response :no_content
    assert ProviderMerchant.exists?(provider_merchant.id)
    assert_nil transactions(:one).reload.merchant_id
    assert FamilyMerchantAssociation.find_by(family: @user.family, merchant: provider_merchant).unlinked_at.present?
  end

  test "destroy returns 404 for another family's merchant" do
    other = @other_family_user.family.merchants.create!(name: "Other Merchant")

    delete api_v1_merchant_url(other), headers: api_headers(read_write_api_key)

    assert_response :not_found
    assert Merchant.exists?(other.id)
  end

  test "destroy requires a writable key and a non-guest user" do
    delete api_v1_merchant_url(merchants(:netflix))
    assert_response :unauthorized

    delete api_v1_merchant_url(merchants(:netflix)), headers: api_headers(read_only_api_key)
    assert_response :forbidden

    delete api_v1_merchant_url(merchants(:netflix)), headers: api_headers(guest_api_key)
    assert_response :forbidden

    assert Merchant.exists?(merchants(:netflix).id)
  end

  # Merge
  test "merge moves transactions to the target and deletes family sources" do
    target = merchants(:netflix)
    source = merchants(:amazon)

    post merge_api_v1_merchants_url,
      params: { target_id: target.id, source_ids: [ source.id, target.id ] },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 1, body["merged_count"]
    assert_equal target.id, body["merchant"]["id"]
    assert_equal target.id, transactions(:one).reload.merchant_id
    assert_not Merchant.exists?(source.id)
  end

  test "merge keeps a provider merchant source for other families" do
    provider_merchant = provider_merchant_on_family_transaction

    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ provider_merchant.id ] },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :success
    assert ProviderMerchant.exists?(provider_merchant.id)
    assert_equal merchants(:netflix).id, transactions(:one).reload.merchant_id
  end

  test "merge returns 404 for an unknown or foreign target" do
    other = @other_family_user.family.merchants.create!(name: "Other Merchant")

    [ SecureRandom.uuid, other.id ].each do |target_id|
      post merge_api_v1_merchants_url,
        params: { target_id: target_id, source_ids: [ merchants(:amazon).id ] },
        headers: api_headers(read_write_api_key),
        as: :json

      assert_response :not_found
    end
    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "merge returns 422 without usable sources" do
    other = @other_family_user.family.merchants.create!(name: "Other Merchant")

    [ [], [ merchants(:netflix).id ], [ other.id ] ].each do |source_ids|
      post merge_api_v1_merchants_url,
        params: { target_id: merchants(:netflix).id, source_ids: source_ids },
        headers: api_headers(read_write_api_key),
        as: :json

      assert_response :unprocessable_entity
      assert_equal "invalid_merchants", JSON.parse(response.body)["error"]
    end
    assert Merchant.exists?(other.id)
  end

  test "merge requires a writable key and a non-guest user" do
    params = { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] }

    post merge_api_v1_merchants_url, params: params, as: :json
    assert_response :unauthorized

    post merge_api_v1_merchants_url, params: params, headers: api_headers(read_only_api_key), as: :json
    assert_response :forbidden

    post merge_api_v1_merchants_url, params: params, headers: api_headers(guest_api_key), as: :json
    assert_response :forbidden

    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "create returns 500 json when saving fails unexpectedly" do
    FamilyMerchant.any_instance.stubs(:save).raises(StandardError, "boom")

    post api_v1_merchants_url, params: { merchant: { name: "Y" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :internal_server_error
    assert_equal "internal_server_error", JSON.parse(response.body)["error"]
  end

  test "update returns 500 json when saving fails unexpectedly" do
    FamilyMerchant.any_instance.stubs(:update!).raises(StandardError, "boom")

    patch api_v1_merchant_url(merchants(:netflix)), params: { merchant: { name: "X" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :internal_server_error
  end

  test "destroy returns 500 json when deleting fails unexpectedly" do
    FamilyMerchant.any_instance.stubs(:destroy!).raises(StandardError, "boom")

    delete api_v1_merchant_url(merchants(:netflix)), headers: api_headers(read_write_api_key)

    assert_response :internal_server_error
  end

  test "merge returns 500 json when merging fails unexpectedly" do
    Merchant::Merger.any_instance.stubs(:merge!).raises(StandardError, "boom")

    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :internal_server_error
  end

  # Account permissions: converting, unlinking, deleting and merging rewrite the
  # family's transactions and recurring series in every account that uses the merchant.
  test "writes refuse a merchant also used in an account the caller can only read" do
    shared = ProviderMerchant.create!(name: "Both Accounts", source: "plaid")
    create_transaction(account: accounts(:depository), merchant: shared)
    read_only_entry = create_transaction(account: accounts(:credit_card), merchant: shared)

    patch api_v1_merchant_url(shared), params: { merchant: { name: "Ours" } }, headers: api_headers(member_api_key), as: :json
    assert_response :forbidden
    assert_equal "forbidden", JSON.parse(response.body)["error"]

    delete api_v1_merchant_url(shared), headers: api_headers(member_api_key)
    assert_response :forbidden

    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ shared.id ] },
      headers: api_headers(member_api_key),
      as: :json
    assert_response :forbidden

    assert_equal shared.id, read_only_entry.reload.entryable.merchant_id
    assert_not @user.family.merchants.exists?(name: "Ours")
  end

  test "writes refuse a merchant also used in an account the caller can't see" do
    shared = ProviderMerchant.create!(name: "Partly Hidden", source: "plaid")
    create_transaction(account: accounts(:depository), merchant: shared)
    hidden_entry = create_transaction(account: accounts(:investment), merchant: shared)

    delete api_v1_merchant_url(shared), headers: api_headers(member_api_key)

    assert_response :forbidden
    assert_equal shared.id, hidden_entry.reload.entryable.merchant_id
  end

  test "deleting a family merchant also needs access to the accounts of its recurring series" do
    transactions(:one).update!(merchant: nil) # leave only amazon's series, on the member's read-only card

    delete api_v1_merchant_url(merchants(:amazon)), headers: api_headers(member_api_key)

    assert_response :forbidden
    assert Merchant.exists?(merchants(:amazon).id)
    assert RecurringTransaction.exists?(recurring_transactions(:inactive_subscription).id)
  end

  test "any member can delete a merchant nothing uses" do
    unused = @user.family.merchants.create!(name: "Never Used")

    delete api_v1_merchant_url(unused), headers: api_headers(member_api_key)

    assert_response :no_content
    assert_not Merchant.exists?(unused.id)
  end

  test "converting a provider merchant moves the family's bills with its transactions" do
    provider_merchant = provider_merchant_on_family_transaction
    series = @user.family.recurring_transactions.create!(series_attributes(merchant: provider_merchant))

    patch api_v1_merchant_url(provider_merchant), params: { merchant: { name: "Acme (ours)" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :success
    assert_equal JSON.parse(response.body)["id"], series.reload.merchant_id
  end

  test "converting returns 422 and changes nothing when a bill would collide" do
    provider_merchant = provider_merchant_on_family_transaction
    series = @user.family.recurring_transactions.create!(series_attributes(merchant: provider_merchant))
    @user.family.recurring_transactions.create!(series_attributes(merchant: merchants(:netflix)))

    patch api_v1_merchant_url(provider_merchant), params: { merchant: { name: "Netflix" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :unprocessable_entity
    assert_equal "recurring_series_conflict", JSON.parse(response.body)["error"]
    assert_equal provider_merchant.id, transactions(:one).reload.merchant_id
    assert_equal provider_merchant.id, series.reload.merchant_id
  end

  test "converting needs write access to the accounts of the merchant's bills" do
    account_shares(:credit_card_shared_with_member).update!(permission: "read_write")
    provider_merchant = ProviderMerchant.create!(name: "Card Bill", source: "plaid")
    create_transaction(account: accounts(:depository), merchant: provider_merchant)
    @user.family.recurring_transactions.create!(series_attributes(merchant: provider_merchant).merge(account: accounts(:credit_card)))

    patch api_v1_merchant_url(provider_merchant), params: { merchant: { name: "Card Bill (ours)" } }, headers: api_headers(member_api_key), as: :json

    assert_response :forbidden
  end

  test "merchant attributes of the wrong type are rejected, not dropped" do
    [ { name: "Arr", color: [ "#4da568" ] }, { name: { first: "x" } }, { name: "Web", website_url: 42 } ].each do |merchant|
      assert_no_difference -> { @user.family.merchants.count } do
        post api_v1_merchants_url, params: { merchant: merchant }, headers: api_headers(read_write_api_key), as: :json
      end
      assert_response :bad_request
    end

    patch api_v1_merchant_url(merchants(:netflix)), params: { merchant: { color: [ "#4da568" ] } }, headers: api_headers(read_write_api_key), as: :json
    assert_response :bad_request
    assert_equal "#fd7f6f", merchants(:netflix).reload.color
  end

  test "merge accepts form-encoded ids" do
    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] },
      headers: api_headers(read_write_api_key)

    assert_response :success
    assert_not Merchant.exists?(merchants(:amazon).id)
  end

  test "merge reads ids from the query string when a JSON body doesn't carry them" do
    post merge_api_v1_merchants_url(target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ]),
      params: "{}",
      headers: api_headers(read_write_api_key).merge("Content-Type" => "application/json")

    assert_response :success
    assert_not Merchant.exists?(merchants(:amazon).id)
  end

  test "merge reads ids from the query string when the JSON body is empty" do
    post merge_api_v1_merchants_url(target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ]),
      params: "",
      headers: api_headers(read_write_api_key).merge("Content-Type" => "application/json")

    assert_response :success
    assert_not Merchant.exists?(merchants(:amazon).id)
  end

  test "merge rejects a JSON body whose source_ids isn't a list, even with ids in the query string" do
    post merge_api_v1_merchants_url(target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ]),
      params: { source_ids: nil }.to_json,
      headers: api_headers(read_write_api_key).merge("Content-Type" => "application/json")

    assert_response :bad_request
    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "merge rejects a JSON body whose target_id isn't a single id, even with ids in the query string" do
    post merge_api_v1_merchants_url(target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ]),
      params: { target_id: [] }.to_json,
      headers: api_headers(read_write_api_key).merge("Content-Type" => "application/json")

    assert_response :bad_request
    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "merge rejects a null among source_ids instead of merging the rest" do
    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id, nil ] }.to_json,
      headers: api_headers(read_write_api_key).merge("Content-Type" => "application/json")

    assert_response :bad_request
    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "deleting or merging needs write access to accounts with recurring series, not just annotate" do
    account_shares(:credit_card_shared_with_member).update!(permission: "read_write") # annotate, but not write
    transactions(:one).update!(merchant: nil) # leave only amazon's series, on the card

    delete api_v1_merchant_url(merchants(:amazon)), headers: api_headers(member_api_key)
    assert_response :forbidden

    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] },
      headers: api_headers(member_api_key),
      as: :json
    assert_response :forbidden

    assert_equal merchants(:amazon).id, recurring_transactions(:inactive_subscription).reload.merchant_id
  end

  test "annotate access is enough to unlink a provider merchant from transactions" do
    account_shares(:credit_card_shared_with_member).update!(permission: "read_write")
    shared = ProviderMerchant.create!(name: "Card Only", source: "plaid")
    entry = create_transaction(account: accounts(:credit_card), merchant: shared)

    delete api_v1_merchant_url(shared), headers: api_headers(member_api_key)

    assert_response :no_content
    assert_nil entry.reload.entryable.merchant_id
  end

  test "a member who can change every affected account can convert a provider merchant" do
    provider_merchant = ProviderMerchant.create!(name: "Mine Only", source: "plaid")
    entry = create_transaction(account: accounts(:depository), merchant: provider_merchant)

    patch api_v1_merchant_url(provider_merchant), params: { merchant: { name: "Mine (ours)" } }, headers: api_headers(member_api_key), as: :json

    assert_response :success
    assert_equal JSON.parse(response.body)["id"], entry.reload.entryable.merchant_id
  end

  test "renaming a family merchant rewrites no transactions, so it needs no account access" do
    patch api_v1_merchant_url(merchants(:amazon)), params: { merchant: { name: "Amazon Store" } }, headers: api_headers(member_api_key), as: :json

    assert_response :success
    assert_equal "Amazon Store", merchants(:amazon).reload.name
  end

  test "merge keeps the source's recurring series under the target" do
    series = recurring_transactions(:inactive_subscription)

    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :success
    assert_equal merchants(:netflix).id, series.reload.merchant_id
  end

  test "merge returns 422 and changes nothing when a recurring series would collide" do
    source_series = recurring_transactions(:inactive_subscription)
    @user.family.recurring_transactions.create!(
      account: source_series.account, merchant: merchants(:netflix), amount: source_series.amount, currency: source_series.currency,
      expected_day_of_month: 20, next_expected_date: 1.month.from_now.to_date, last_occurrence_date: Date.current,
      status: "active", occurrence_count: 1
    )

    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :unprocessable_entity
    assert_equal "recurring_series_conflict", JSON.parse(response.body)["error"]
    assert Merchant.exists?(merchants(:amazon).id)
    assert_equal merchants(:amazon).id, transactions(:one).reload.merchant_id
    assert_equal merchants(:amazon).id, source_series.reload.merchant_id
  end

  test "merge rejects a target_id or source_ids of the wrong shape" do
    [
      { target_id: [ merchants(:netflix).id, merchants(:one).id ], source_ids: [ merchants(:amazon).id ] },
      { target_id: merchants(:netflix).id, source_ids: { id: merchants(:amazon).id } },
      { target_id: merchants(:netflix).id }
    ].each do |params|
      post merge_api_v1_merchants_url, params: params, headers: api_headers(read_write_api_key), as: :json

      assert_response :bad_request
    end
    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "merge requires source_ids to be a list, not a single id" do
    post merge_api_v1_merchants_url,
      params: { target_id: merchants(:netflix).id, source_ids: merchants(:amazon).id },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :bad_request
    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "merge into a provider merchant is refused while a rule splits to a source" do
    provider_target = provider_merchant_on_family_transaction
    rule = @user.family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "bundle")
    rule.actions.build(action_type: "split_transaction", value: {
      splits: [
        { name: "A", type: "percentage", share: "50", merchant_id: merchants(:amazon).id },
        { name: "B", type: "percentage", share: "50" }
      ]
    }.to_json)
    rule.save!

    post merge_api_v1_merchants_url,
      params: { target_id: provider_target.id, source_ids: [ merchants(:amazon).id ] },
      headers: api_headers(read_write_api_key),
      as: :json

    assert_response :unprocessable_entity
    assert_equal "split_rule_conflict", JSON.parse(response.body)["error"]
    assert Merchant.exists?(merchants(:amazon).id)
  end

  # Skipping validation stands in for a concurrent write that passed it first,
  # so the family/name unique index is what rejects the duplicate.
  test "a name taken by a concurrent create returns 422, not 500" do
    FamilyMerchant.any_instance.stubs(:valid?).returns(true)

    post api_v1_merchants_url, params: { merchant: { name: merchants(:netflix).name, color: "#4da568" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
  end

  test "a name taken by a concurrent rename returns 422, not 500" do
    FamilyMerchant.any_instance.stubs(:valid?).returns(true)

    patch api_v1_merchant_url(merchants(:netflix)), params: { merchant: { name: merchants(:amazon).name } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :unprocessable_entity
    assert_equal "validation_failed", JSON.parse(response.body)["error"]
    assert_equal "Netflix", merchants(:netflix).reload.name
  end

  test "other unique violations are still unexpected errors" do
    FamilyMerchant.any_instance.stubs(:update!).raises(ActiveRecord::RecordNotUnique, "duplicate key value violates unique constraint \"some_other_index\"")

    patch api_v1_merchant_url(merchants(:netflix)), params: { merchant: { name: "Racing" } }, headers: api_headers(read_write_api_key), as: :json

    assert_response :internal_server_error
  end

  private

    def auth_headers
      { "Authorization" => "Bearer #{@access_token.token}" }
    end

    def read_write_api_key
      @read_write_api_key ||= ApiKey.create!(
        user: @user,
        name: "Test RW Key",
        key: ApiKey.generate_secure_key,
        scopes: %w[read_write],
        source: "web"
      )
    end

    def read_only_api_key
      @read_only_api_key ||= ApiKey.create!(
        user: @user,
        name: "Test RO Key",
        key: ApiKey.generate_secure_key,
        scopes: %w[read],
        source: "mobile"
      )
    end

    def guest_api_key
      @guest_api_key ||= ApiKey.create!(
        user: family_guest,
        name: "Test Guest Key",
        key: ApiKey.generate_secure_key,
        scopes: %w[read_write],
        source: "web"
      )
    end

    # A synced (shared) merchant on one of this family's transactions.
    def provider_merchant_on_family_transaction
      ProviderMerchant.create!(name: "Acme Synced", source: "plaid").tap do |provider_merchant|
        transactions(:one).update!(merchant: provider_merchant)
      end
    end

    def series_attributes(merchant:)
      {
        account: accounts(:depository), merchant: merchant, amount: 42, currency: "USD", expected_day_of_month: 3,
        next_expected_date: 1.month.from_now.to_date, last_occurrence_date: Date.current, status: "active", occurrence_count: 2
      }
    end

    def member_api_key
      @member_api_key ||= ApiKey.create!(
        user: users(:family_member), name: "Member Key", key: ApiKey.generate_secure_key, scopes: %w[read_write], source: "web"
      )
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.plain_key }
    end

    def csv_file(content, filename: "merchants.csv")
      uploaded_file(filename: filename, content_type: "text/csv", content: content)
    end
end
