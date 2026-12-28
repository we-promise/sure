require "test_helper"

class MerchantContextIconsControllerTest < ActionDispatch::IntegrationTest
  ICON = "https://media.brand.dev/00000000-0000-4000-8000-000000000000.png"

  setup do
    @user = users(:family_admin)
    @user.update!(role: :super_admin)
    sign_in @user
    FamilyMerchant::ContextIcon.stubs(:shared_cache?).returns(true)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Setting.stubs(:brand_fetch_client_id).returns(nil)
    @merchant = merchants(:netflix)
    @merchant.update!(website_url: "https://www.linear.app/", logo_url: nil)
    @path = family_merchant_context_icon_path(@merchant)
    @consent = { confirmed: "1", domain: "linear.app" }
  end

  test "opening and cancelling the dialog never calls the provider" do
    ContextMerchantIconClient.any_instance.expects(:fetch).never
    configured do
      get new_family_merchant_context_icon_path(@merchant)
      assert_response :success
      assert_select "input[name=domain][value='linear.app']"
      assert_select "button[name=confirmed][value='1']"
      assert_not_includes response.body, "test-only"
      post @path, params: { domain: "linear.app" }
      assert_response :unprocessable_entity
      post @path, params: @consent.merge(domain: "elsewhere.com")
      assert_nil @merchant.reload.logo_url
    end
  end

  test "a confirmed lookup stores only the public link and removal works after disabling the key" do
    ContextMerchantIconClient.any_instance.expects(:fetch).with("linear.app", "test-only").once.returns(ICON)
    configured do
      post @path, params: @consent
      assert_redirected_to family_merchants_path
      assert_equal ICON, @merchant.reload.logo_url
      assert_not @merchant.logo.attached?
      post @path, params: @consent
      with_env_overrides("CONTEXT_DEV_API_KEY" => nil) { delete @path }
      assert_nil @merchant.reload.logo_url
    end
  end

  test "removing a Context icon after enabling Brandfetch restores initials" do
    @merchant.update!(logo_url: ICON)
    Setting.stubs(:brand_fetch_client_id).returns("configured")
    ContextMerchantIconClient.any_instance.expects(:fetch).never

    with_self_hosting do
      delete @path
      assert_redirected_to family_merchants_path
      assert_nil @merchant.reload.logo_url
    end
  end

  test "an uploaded logo hides removal and protects the underlying icon from a stale request" do
    @merchant.update!(logo_url: ICON)
    configured do
      get family_merchants_path, params: { family_search: @merchant.name }
      assert_select "form[action=?]", @path, count: 1

      @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
      get family_merchants_path, params: { family_search: @merchant.name }
      assert_response :success
      assert_select "form[action=?]", @path, count: 0
      assert_select "a[href=?]", new_family_merchant_context_icon_path(@merchant), count: 0

      delete @path
      assert_response :unprocessable_entity
      assert_equal ICON, @merchant.reload[:logo_url]
      assert @merchant.logo.attached?
    end
  end

  test "a manager cannot look up another household's merchant or a global merchant" do
    other = families(:empty).merchants.create!(name: "Other", website_url: "linear.app")
    shared = ProviderMerchant.create!(name: "Shared", source: "plaid", website_url: "linear.app")
    ContextMerchantIconClient.any_instance.expects(:fetch).never
    configured do
      [ other, shared ].each do |record|
        post family_merchant_context_icon_path(record.id), params: @consent
        assert_response :not_found
      end
    end
  end

  test "family membership alone cannot spend the host's credits" do
    User.any_instance.stubs(:manages_instance_settings?).returns(false)
    ContextMerchantIconClient.any_instance.expects(:fetch).never
    configured do
      post @path, params: @consent
      assert_response :forbidden
    end
  end

  test "no request on a managed instance, without a key or with Brandfetch" do
    ContextMerchantIconClient.any_instance.expects(:fetch).never
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    post @path, params: @consent
    assert_response :forbidden
    configured do
      with_env_overrides("CONTEXT_DEV_API_KEY" => nil) { post @path, params: @consent }
      Setting.stubs(:brand_fetch_client_id).returns("configured")
      post @path, params: @consent
      assert_nil @merchant.reload.logo_url
    end
  end

  test "a failed lookup keeps initials and limits immediate repeats" do
    ContextMerchantIconClient.any_instance.expects(:fetch).once.returns(nil)
    configured do
      2.times { post @path, params: @consent }
      assert_equal I18n.t("merchant_context_icons.create.limited"), flash[:alert]
      assert_nil @merchant.reload.logo_url
    end
  end

  test "an uploaded logo or existing provider link prevents lookup" do
    ContextMerchantIconClient.any_instance.expects(:fetch).never
    configured do
      @merchant.update!(logo_url: "https://example.org/logo.png")
      post @path, params: @consent
      assert_equal "https://example.org/logo.png", @merchant.reload.logo_url
      @merchant.update!(logo_url: nil)
      @merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")
      post @path, params: @consent
      assert @merchant.reload.logo.attached?
    end
  end

  private
    def configured(&block)
      with_self_hosting do
        with_env_overrides("CONTEXT_DEV_API_KEY" => "test-only", &block)
      end
    end
end
