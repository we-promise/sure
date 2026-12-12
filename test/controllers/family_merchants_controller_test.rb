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

  test "merge reports a recurring series conflict and changes nothing" do
    source_series = recurring_transactions(:inactive_subscription)
    @user.family.recurring_transactions.create!(
      account: source_series.account, merchant: merchants(:netflix), amount: source_series.amount, currency: source_series.currency,
      expected_day_of_month: 20, next_expected_date: 1.month.from_now.to_date, last_occurrence_date: Date.current,
      status: "active", occurrence_count: 1
    )

    post perform_merge_family_merchants_path, params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] }

    assert_redirected_to merge_family_merchants_path
    assert_equal I18n.t("family_merchants.perform_merge.recurring_series_conflict"), flash[:alert]
    assert Merchant.exists?(merchants(:amazon).id)
    assert_equal merchants(:amazon).id, transactions(:one).reload.merchant_id
    assert_equal merchants(:amazon).id, source_series.reload.merchant_id
  end

  test "merge into a provider merchant reports a split rule conflict" do
    provider_target = ProviderMerchant.create!(name: "Synced Target", source: "plaid")
    transactions(:one).update!(merchant: provider_target)
    rule = @user.family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "bundle")
    rule.actions.build(action_type: "split_transaction", value: {
      splits: [
        { name: "A", type: "percentage", share: "50", merchant_id: merchants(:amazon).id },
        { name: "B", type: "percentage", share: "50" }
      ]
    }.to_json)
    rule.save!

    post perform_merge_family_merchants_path, params: { target_id: provider_target.id, source_ids: [ merchants(:amazon).id ] }

    assert_redirected_to merge_family_merchants_path
    assert_equal I18n.t("family_merchants.perform_merge.split_rule_conflict"), flash[:alert]
    assert Merchant.exists?(merchants(:amazon).id)
  end

  test "converting a provider merchant reports a bill conflict and changes nothing" do
    provider_merchant = ProviderMerchant.create!(name: "Acme Synced", source: "plaid")
    transactions(:one).update!(merchant: provider_merchant)
    series = @user.family.recurring_transactions.create!(
      account: accounts(:depository), merchant: provider_merchant, amount: 42, currency: "USD", expected_day_of_month: 3,
      next_expected_date: 1.month.from_now.to_date, last_occurrence_date: Date.current, status: "active", occurrence_count: 2
    )
    @user.family.recurring_transactions.create!(
      account: accounts(:depository), merchant: merchants(:netflix), amount: 42, currency: "USD", expected_day_of_month: 3,
      next_expected_date: 1.month.from_now.to_date, last_occurrence_date: Date.current, status: "active", occurrence_count: 2
    )

    patch family_merchant_path(provider_merchant), params: { provider_merchant: { name: "Netflix" } }

    assert_redirected_to family_merchants_path
    assert_equal I18n.t("family_merchants.update.recurring_series_conflict"), flash[:alert]
    assert_equal provider_merchant.id, transactions(:one).reload.merchant_id
    assert_equal provider_merchant.id, series.reload.merchant_id
  end

  test "merge needs write access to the accounts of the sources' bills" do
    sign_in users(:family_member) # amazon's bill is on the card, read-only for this member

    post perform_merge_family_merchants_path, params: { target_id: merchants(:netflix).id, source_ids: [ merchants(:amazon).id ] }

    assert_redirected_to merge_family_merchants_path
    assert_equal I18n.t("family_merchants.perform_merge.account_access_denied"), flash[:alert]
    assert Merchant.exists?(merchants(:amazon).id)
    assert_equal merchants(:amazon).id, recurring_transactions(:inactive_subscription).reload.merchant_id
  end

  test "converting a provider merchant needs access to every account it's used in" do
    provider_merchant = ProviderMerchant.create!(name: "Card Shop", source: "plaid")
    transactions(:one).update!(merchant: provider_merchant)
    Entry.create!(account: accounts(:credit_card), name: "Card Shop", date: Date.current, currency: "USD", amount: 5,
                  entryable: Transaction.new(merchant: provider_merchant))
    sign_in users(:family_member) # the card is read-only for this member

    patch family_merchant_path(provider_merchant), params: { provider_merchant: { name: "Card Shop (ours)" } }

    assert_redirected_to family_merchants_path
    assert_equal I18n.t("family_merchants.update.account_access_denied"), flash[:alert]
    assert_equal provider_merchant.id, transactions(:one).reload.merchant_id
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
