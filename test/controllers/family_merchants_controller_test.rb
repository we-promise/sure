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

  test "should create merchant with a manually entered iban" do
    post family_merchants_url, params: { family_merchant: { name: "Landlord", account_identifier: "de89 3704 0044 0532 0130 00" } }

    created_merchant = FamilyMerchant.find_by(name: "Landlord")
    assert_equal "DE89370400440532013000", created_merchant.account_identifier # pipelock:ignore IBAN
  end

  test "should update merchant iban" do
    patch family_merchant_url(@merchant), params: { family_merchant: { name: @merchant.name, account_identifier: "AT611904300234573201" } } # pipelock:ignore IBAN
    assert_equal "AT611904300234573201", @merchant.reload.account_identifier # pipelock:ignore IBAN
  end

  test "edit form never renders the stored iban" do
    @merchant.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    get edit_family_merchant_url(@merchant)

    assert_response :success
    refute_includes response.body, "AT611904300234573201" # pipelock:ignore IBAN
    assert_select "input[type=checkbox][name='family_merchant[remove_account_identifier]'][aria-labelledby='family_merchant_remove_account_identifier_label']", 1
    assert_select "#family_merchant_remove_account_identifier_label", text: I18n.t("bank_account_identification.fields.remove_label")
  end

  test "iban field is a plain text field that shows only the stored last four" do
    @merchant.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    get edit_family_merchant_url(@merchant)

    assert_response :success
    # Not type=password: password managers would offer to fill the login
    # password into it, and it would then be saved as the IBAN.
    assert_select "input[type=password][name='family_merchant[account_identifier]']", 0
    assert_select "input[type=text][name='family_merchant[account_identifier]'][autocomplete=off]:not([value])", 1
    assert_select "input[name='family_merchant[account_identifier]'][placeholder^=?]", "•••3201"
    refute_includes response.body, "AT611904300234573201" # pipelock:ignore IBAN
  end

  test "edit form does not render a remove_account_identifier toggle when no iban is stored" do
    get edit_family_merchant_url(@merchant)

    assert_response :success
    assert_select "input[type=checkbox][name='family_merchant[remove_account_identifier]']", 0
  end

  test "update with a blank iban field leaves the stored iban unchanged" do
    @merchant.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch family_merchant_url(@merchant), params: { family_merchant: { name: "New Name", account_identifier: "" } }

    assert_equal "AT611904300234573201", @merchant.reload.account_identifier # pipelock:ignore IBAN
    assert_equal "New Name", @merchant.reload.name
  end

  test "update with remove_account_identifier checked clears the stored iban even with a blank field" do
    @merchant.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch family_merchant_url(@merchant), params: { family_merchant: { account_identifier: "", remove_account_identifier: "1" } }

    assert_nil @merchant.reload.account_identifier
  end

  test "a blank iban field on a provider merchant does not trigger a spurious conversion" do
    provider_merchant = ProviderMerchant.create!(name: "Provider Payee", source: "enable_banking", account_identifier: "AT611904300234573201") # pipelock:ignore IBAN
    transactions(:one).update!(merchant: provider_merchant)

    assert_no_difference "FamilyMerchant.count" do
      patch family_merchant_url(provider_merchant), params: { provider_merchant: { name: "Provider Payee", website_url: "", account_identifier: "" } }
    end

    assert_equal "AT611904300234573201", provider_merchant.reload.account_identifier # pipelock:ignore IBAN
    assert_instance_of ProviderMerchant, Merchant.find(provider_merchant.id)
  end

  test "changing only the website of a provider merchant converts it without its shared iban" do
    provider_merchant = ProviderMerchant.create!(name: "Provider Payee", source: "enable_banking", account_identifier: "AT611904300234573201") # pipelock:ignore IBAN
    transactions(:one).update!(merchant: provider_merchant)

    assert_difference "FamilyMerchant.count", 1 do
      patch family_merchant_url(provider_merchant), params: { provider_merchant: { website_url: "https://example.com", account_identifier: "" } }
    end

    assert_nil provider_merchant.reload.website_url, "the shared ProviderMerchant must be untouched"
    converted = @user.family.merchants.find_by(name: "Provider Payee")
    assert_equal "https://example.com", converted.website_url
    assert_nil converted.account_identifier, "an iban on the shared ProviderMerchant may stem from another family"
  end

  test "a website-only edit does not inherit an iban another family merchant already holds" do
    FamilyMerchant.create!(name: "Existing Landlord", family: @user.family, account_identifier: "AT611904300234573201") # pipelock:ignore IBAN
    provider_merchant = ProviderMerchant.create!(name: "Provider Payee", source: "enable_banking", account_identifier: "AT611904300234573201") # pipelock:ignore IBAN
    transactions(:one).update!(merchant: provider_merchant)

    assert_difference "FamilyMerchant.count", 1 do
      patch family_merchant_url(provider_merchant), params: { provider_merchant: { website_url: "https://example.com", account_identifier: "" } }
    end

    assert_redirected_to family_merchants_path
    converted = @user.family.merchants.find_by(name: "Provider Payee")
    assert_equal "https://example.com", converted.website_url
    assert_nil converted.account_identifier
  end

  test "updating iban on a provider merchant converts it to a family merchant instead of mutating the shared record" do
    # A ProviderMerchant is shared across every family it's assigned to; an
    # iban written onto it would be visible to all of them, so the edit must
    # stay with this family.
    provider_merchant = ProviderMerchant.create!(name: "Provider Payee", source: "enable_banking")
    transactions(:one).update!(merchant: provider_merchant)

    assert_difference "FamilyMerchant.count", 1 do
      patch family_merchant_url(provider_merchant), params: { provider_merchant: { account_identifier: "AT611904300234573201" } } # pipelock:ignore IBAN
    end

    assert_redirected_to family_merchants_path
    assert_nil provider_merchant.reload.account_identifier, "the shared ProviderMerchant must be untouched"

    converted = @user.family.merchants.find_by(name: "Provider Payee")
    assert_instance_of FamilyMerchant, converted
    assert_equal "AT611904300234573201", converted.account_identifier # pipelock:ignore IBAN
    assert_equal converted.id, transactions(:one).reload.merchant_id
  end

  test "a failed conversion re-renders the form still targeting the original provider merchant" do
    # Regression: the rescue used to replace @family_merchant with the failed
    # conversion's unsaved (never persisted) FamilyMerchant. _form.html.erb
    # picks its submit URL from `persisted?`, so that form silently posted
    # to FamilyMerchant#create on the next attempt instead of back to this
    # ProviderMerchant's #update -- losing the whole conversion (transaction
    # reassignment, user_modified protection) without any visible error.
    provider_merchant = ProviderMerchant.create!(name: "Provider Payee", source: "enable_banking")
    transactions(:one).update!(merchant: provider_merchant)
    stub_failed_conversion

    assert_no_difference "FamilyMerchant.count" do
      patch family_merchant_url(provider_merchant), params: { provider_merchant: { account_identifier: "AT611904300234573201" } } # pipelock:ignore IBAN
    end

    assert_response :unprocessable_entity
    assert_select "form[action=?]", family_merchant_path(provider_merchant)
    assert_match "has already been taken", response.body
    assert_nil provider_merchant.reload.account_identifier, "the shared ProviderMerchant must still be untouched"
  end

  test "a unique violation on another index is not turned into a form error" do
    FamilyMerchant.any_instance.stubs(:save).raises(
      ActiveRecord::RecordNotUnique.new('duplicate key value violates unique constraint "some_other_index"')
    )

    assert_raises(ActiveRecord::RecordNotUnique) do
      post family_merchants_url, params: { family_merchant: { name: "Race Landlord" } }
    end
  end

  test "a failed update still offers to remove the stored iban" do
    merchant = FamilyMerchant.create!(name: "Stored Landlord", family: @user.family, account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch family_merchant_url(merchant), params: { family_merchant: { name: "", remove_account_identifier: "1" } }

    assert_response :unprocessable_entity
    assert_select "input[type=checkbox][name='family_merchant[remove_account_identifier]']", 1
  end

  test "iban field placeholder keeps the stored last four after a failed update" do
    merchant = FamilyMerchant.create!(name: "Stored Landlord", family: @user.family, account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch family_merchant_url(merchant), params: {
      family_merchant: { name: "", account_identifier: "GB82WEST12345698765432" } # pipelock:ignore IBAN
    }

    assert_response :unprocessable_entity
    assert_select "input[name='family_merchant[account_identifier]'][placeholder^=?]", "•••3201"
    refute_includes response.body, "GB82WEST12345698765432" # pipelock:ignore IBAN
  end

  test "a failed conversion preserves the submitted color" do
    provider_merchant = ProviderMerchant.create!(name: "Provider Payee", source: "enable_banking", color: "#000000")
    transactions(:one).update!(merchant: provider_merchant)
    stub_failed_conversion

    patch family_merchant_url(provider_merchant), params: {
      provider_merchant: { account_identifier: "AT611904300234573201", color: "#4da568" } # pipelock:ignore IBAN
    }

    assert_response :unprocessable_entity
    assert_select "input[name=?][value=?][checked]", "provider_merchant[color]", "#4da568"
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

  private
    def stub_failed_conversion
      invalid = FamilyMerchant.new(name: "Provider Payee", family: @user.family)
      invalid.errors.add(:name, :taken)
      ProviderMerchant.any_instance.stubs(:convert_to_family_merchant_for).raises(ActiveRecord::RecordInvalid.new(invalid))
    end
end
