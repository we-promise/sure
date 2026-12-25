# frozen_string_literal: true

require "test_helper"

class Api::V1::MerchantsControllerTest < ActionDispatch::IntegrationTest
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
    headers = api_headers(read_only_api_key)
    @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
    get api_v1_merchant_url(@merchant), headers: headers
    original = response.parsed_body.fetch("logo_url")
    travel 2.hours do
      get api_v1_merchant_url(@merchant), headers: headers
      assert_equal original, response.parsed_body.fetch("logo_url")
      get original, headers: headers
      assert_response :success
    end
    @merchant.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "replacement.png", content_type: "image/png")
    get api_v1_merchant_url(@merchant), headers: headers
    replacement = response.parsed_body.fetch("logo_url")
    assert_not_equal original, replacement

    get original, headers: headers
    assert_response :not_found
    get replacement, headers: headers
    assert_response :success
    assert_equal @merchant.logo.variant(:small).processed.download, response.body
  end

  test "logo returns not found when an uploaded PNG cannot be decoded" do
    truncated_png = StringIO.new(File.binread(file_fixture("profile_image.png"), 8))
    @merchant.logo.attach(io: truncated_png, filename: "truncated.png", content_type: "image/png")
    assert_equal "image/png", @merchant.logo.blob.content_type

    get logo_api_v1_merchant_url(@merchant), headers: api_headers(read_only_api_key)
    assert_response :not_found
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

    def api_headers(api_key)
      { "X-Api-Key" => api_key.plain_key }
    end

    def csv_file(content, filename: "merchants.csv")
      uploaded_file(filename: filename, content_type: "text/csv", content: content)
    end
end
