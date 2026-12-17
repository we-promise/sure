require "test_helper"

class FamilyMerchantsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @merchant = merchants(:netflix)
  end

  test "index" do
    get family_merchants_path
    assert_response :success
  end

  # A ProviderMerchant is shared by every family whose transactions use it, so
  # one family's edit must not change what the others see.
  test "changing a provider merchant's website gives only this family its own merchant" do
    shared = ProviderMerchant.create!(name: "Coffee Co", source: "plaid", website_url: "https://coffee.example")
    transaction = Transaction.joins(entry: :account).merge(@user.accessible_accounts).first
    transaction.update!(merchant: shared)

    assert_difference -> { @user.family.merchants.count }, 1 do
      patch family_merchant_url(shared), params: { provider_merchant: { name: "Coffee Co", website_url: "https://attacker.example" } }
    end

    assert_redirected_to family_merchants_path
    assert_equal "https://coffee.example", shared.reload.website_url

    own = transaction.reload.merchant
    assert_instance_of FamilyMerchant, own
    assert_equal "https://attacker.example", own.website_url
  end

  test "changing a provider merchant's website reuses an existing same-name family merchant" do
    shared = ProviderMerchant.create!(name: "Coffee Co", source: "plaid", website_url: "https://coffee.example")
    existing = @user.family.merchants.create!(name: "Coffee Co", website_url: "https://old.example")
    transaction = Transaction.joins(entry: :account).merge(@user.accessible_accounts).first
    transaction.update!(merchant: shared)

    assert_no_difference -> { @user.family.merchants.count } do
      patch family_merchant_url(shared), params: { provider_merchant: { name: "Coffee Co", website_url: "https://attacker.example" } }
    end

    assert_redirected_to family_merchants_path
    assert_equal existing, transaction.reload.merchant
    assert_equal "https://attacker.example", existing.reload.website_url
  end

  test "saving a provider merchant unchanged keeps using the shared merchant" do
    shared = ProviderMerchant.create!(name: "Coffee Co", source: "plaid", website_url: "https://coffee.example")
    transaction = Transaction.joins(entry: :account).merge(@user.accessible_accounts).first
    transaction.update!(merchant: shared)

    assert_no_difference -> { @user.family.merchants.count } do
      patch family_merchant_url(shared), params: { provider_merchant: { name: "Coffee Co", website_url: "https://coffee.example" } }
    end

    assert_redirected_to family_merchants_path
    assert_equal shared, transaction.reload.merchant
  end

  test "new" do
    get new_family_merchant_path
    assert_response :success
  end

  test "should create merchant" do
    assert_difference("FamilyMerchant.count") do
      post family_merchants_url, params: { family_merchant: { name: "new merchant", color: "#000000" } }
    end

    assert_redirected_to family_merchants_path
    created_merchant = FamilyMerchant.find_by(name: "new merchant")
    assert_equal "#000000", created_merchant.color
  end

  test "should update merchant" do
    patch family_merchant_url(@merchant), params: { family_merchant: { name: "new name", color: "#000000" } }
    assert_redirected_to family_merchants_path
    assert_equal "#000000", @merchant.reload.color
  end

  test "index restores the list state remembered for this session" do
    get family_merchants_path(per_page: 100, family_page: 2, family_search: "net")
    assert_response :success

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 100, family_page: 2, family_search: "net")
  end

  test "editing a merchant returns to the list with the chosen page size" do
    get family_merchants_path(per_page: 100)

    patch family_merchant_url(@merchant), params: { family_merchant: { name: "new name", color: "#000000" } }
    follow_redirect!

    assert_redirected_to family_merchants_path(per_page: 100)
  end

  test "deleting a merchant returns to the list with the chosen page size" do
    get family_merchants_path(per_page: 100)

    delete family_merchant_url(@merchant)
    follow_redirect!

    assert_redirected_to family_merchants_path(per_page: 100)
  end

  test "clearing the search forgets it for the session" do
    get family_merchants_path(per_page: 100, family_search: "net")
    get family_merchants_path(per_page: 100, family_search: "")

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 100)
  end

  test "index ignores unknown and non-scalar params when remembering the list state" do
    get family_merchants_path(per_page: 100, family_search: [ "net" ], other: "x")

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 100)
  end

  test "index does not remember page values pagination would reject" do
    get family_merchants_path(per_page: 100)
    # The request itself still fails once; it just must not be replayed.
    assert_raises(Pagy::VariableError) do
      get family_merchants_path(per_page: 100, family_page: "0", provider_page: "abc")
    end

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 100)
  end

  test "index remembers page values with leading zeros as pagination reads them" do
    get family_merchants_path(per_page: 100, family_page: "02")

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 100, family_page: 2)
  end

  test "index does not store the list state again when a JSON number matches it" do
    get family_merchants_path(per_page: 100)

    Session.any_instance.expects(:set_merchant_page_params).never
    get family_merchants_path, params: { per_page: 100 }, headers: { "Accept" => "text/html" }, as: :json
    assert_response :success
  end

  test "index remembers list params sent as JSON numbers" do
    get family_merchants_path, params: { per_page: 100 }, headers: { "Accept" => "text/html" }, as: :json
    assert_response :success

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 100)
  end

  test "index uses list params sent in a JSON body instead of the stored state" do
    get family_merchants_path(per_page: 100)

    get family_merchants_path, params: { per_page: 20 }, headers: { "Accept" => "text/html" }, as: :json
    assert_response :success

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 20)
  end

  test "index keeps the stored state when only unknown params are sent" do
    get family_merchants_path(per_page: 100)
    get family_merchants_path(other: "x")
    assert_response :success

    get family_merchants_path
    assert_redirected_to family_merchants_path(per_page: 100)
  end

  test "pagination links are not prefetched so a clicked page is remembered" do
    provider_merchant = ProviderMerchant.create!(name: "Prefetch Provider", source: "plaid", provider_merchant_id: "prefetch-provider")
    entries(:transaction).transaction.update!(merchant: provider_merchant)

    get family_merchants_path

    # One pagination for family merchants, one for provider merchants.
    assert_select "div[data-turbo-prefetch=false] nav", count: 2
  end

  test "edit keeps return_to in the form" do
    get edit_family_merchant_url(@merchant, return_to: merchant_path(@merchant))

    assert_select "input[type=hidden][name=return_to][value=?]", merchant_path(@merchant)
  end

  test "update returns to the given path" do
    patch family_merchant_url(@merchant), params: { return_to: merchant_path(@merchant), family_merchant: { name: "new name" } }

    assert_redirected_to merchant_path(@merchant)
  end

  test "update ignores an external return_to" do
    [ "//evil.example", "/\t/evil.example" ].each do |return_to|
      patch family_merchant_url(@merchant), params: { return_to: return_to, family_merchant: { name: "new name" } }

      assert_redirected_to family_merchants_path
    end
  end

  test "should upload merchant logo" do
    patch family_merchant_url(@merchant), params: {
      family_merchant: { logo: file_fixture_upload("profile_image.png", "image/png", :binary) }
    }

    assert_redirected_to family_merchants_path
    assert @merchant.reload.logo.attached?
  end

  test "should remove merchant logo" do
    @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")

    patch family_merchant_url(@merchant), params: { family_merchant: { remove_logo: "1" } }

    assert_redirected_to family_merchants_path
    assert_not @merchant.reload.logo.attached?
  end

  test "should destroy merchant" do
    assert_difference("FamilyMerchant.count", -1) do
      delete family_merchant_url(@merchant)
    end

    assert_redirected_to family_merchants_path
  end

  test "guest cannot create merchant" do
    sign_in family_guest

    assert_no_difference("FamilyMerchant.count") do
      post family_merchants_url, params: { family_merchant: { name: "Guest Merchant" } }
    end

    assert_redirected_to accounts_url
  end

  test "guest cannot destroy merchant" do
    sign_in family_guest

    assert_no_difference("FamilyMerchant.count") do
      delete family_merchant_url(@merchant)
    end

    assert_redirected_to accounts_url
  end

  test "member can create merchant" do
    sign_in users(:family_member)

    assert_difference("FamilyMerchant.count") do
      post family_merchants_url, params: { family_merchant: { name: "Member Merchant" } }
    end

    assert_redirected_to family_merchants_path
  end

  test "should create merchant as json" do
    assert_difference("FamilyMerchant.count") do
      post family_merchants_url(format: :json), params: { family_merchant: { name: "Quick Merchant" } }
    end

    assert_response :created
    response_body = JSON.parse(response.body)
    assert_equal "Quick Merchant", response_body["name"]
    assert response_body["id"].present?
    assert_includes response_body["html"], "data-merchant-select-target=\"option\""
  end

  test "should return json validation errors for duplicate merchant name" do
    assert_no_difference("FamilyMerchant.count") do
      post family_merchants_url(format: :json), params: { family_merchant: { name: @merchant.name } }
    end

    assert_response :unprocessable_entity
    assert JSON.parse(response.body)["errors"].present?
  end

  test "renders html (not turbo-stream) for duplicate merchant name when submitted like a Turbo form" do
    assert_no_difference("FamilyMerchant.count") do
      post family_merchants_url,
        params: { family_merchant: { name: @merchant.name } },
        headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml" }
    end

    assert_response :unprocessable_entity
    assert_equal "text/html", response.media_type
    assert_includes response.body, @merchant.name
  end

  test "enhance enqueues job and redirects" do
    use_ai_routes

    assert_enqueued_jobs 1, only: Ai::GenerationJob do
      post enhance_family_merchants_path
    end
    feature, args = ActiveJob::Arguments.deserialize(enqueued_jobs.last["arguments"])
    assert_equal :enhance_merchants, feature
    assert_equal @user.family.id, Ai::GenerationRun.find(args[:run_id]).family_id

    assert_redirected_to family_merchants_path
  end

  test "enhance that can't be started says so instead of failing" do
    use_ai_routes
    Ai::GenerationRun.stubs(:start!).raises(ActiveRecord::StatementInvalid, "connection lost")

    post enhance_family_merchants_path

    assert_redirected_to family_merchants_path
    assert_equal I18n.t("family_merchants.enhance.enqueue_failed"), flash[:alert]
  end

  test "enhance is refused with the reason when no model can enhance merchants" do
    use_no_ai

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      post enhance_family_merchants_path
    end

    assert_redirected_to root_path
    assert flash[:alert].present?
  end

  test "enhance is refused while no family admin has turned AI on" do
    use_ai_routes
    families(:dylan_family).users.update_all(ai_enabled: false)

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      post enhance_family_merchants_path
    end

    assert_equal Ai::Availability.unavailable(:enhance_merchants, :no_family_consent).message_for(users(:family_admin)), flash[:alert]
  end

  test "the Enhance button shows whenever enhance_merchants has a model, Anthropic included" do
    merchant = ProviderMerchant.create!(name: "Enhanceable Shop", source: "plaid")
    transactions(:one).update_columns(merchant_id: merchant.id)

    with_env_overrides("ANTHROPIC_API_KEY" => "test-key", "LLM_PROVIDER" => "anthropic", "OPENAI_ACCESS_TOKEN" => nil) do
      get family_merchants_path
    end
    assert_includes response.body, enhance_family_merchants_path

    use_no_ai
    get family_merchants_path
    assert_not_includes response.body, enhance_family_merchants_path
  end
end
