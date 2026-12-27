require "application_system_test_case"

class MerchantContextIconsTest < ApplicationSystemTestCase
  setup do
    FamilyMerchant::ContextIcon.stubs(:shared_cache?).returns(true)
  end

  test "review the domain and cost and close without spending credits" do
    user = users(:family_admin)
    user.update!(role: :super_admin)
    Setting.stubs(:brand_fetch_client_id).returns(nil)
    merchant = user.family.merchants.create!(name: "Linear Studio", website_url: "linear.app")
    ContextMerchantIconClient.any_instance.expects(:fetch).never
    login_as user

    with_self_hosting do
      with_env_overrides("CONTEXT_DEV_API_KEY" => "test-only") do
        visit family_merchants_path
        within "tr", text: merchant.name do
          find("[data-DS--menu-target='button']").click
        end
        click_on I18n.t("family_merchants.family_merchant.find_icon")
        within "dialog[open]" do
          assert_text I18n.t("merchant_context_icons.new.disclosure", domain: "linear.app")
          assert_button I18n.t("merchant_context_icons.new.submit")
        end
        page.send_keys(:escape)
        assert_no_selector "dialog[open]"
        assert_nil merchant.reload.logo_url
      end
    end
  end

  test "an unavailable hosted icon falls back to initials on the list and details page" do
    browser = page.driver.browser
    skip "requires Chromium network controls" unless browser.respond_to?(:execute_cdp)

    browser.execute_cdp("Network.enable")
    browser.execute_cdp("Network.setBlockedURLs", urls: [ "*://media.brand.dev/*" ])
    blocked = true

    user = users(:family_admin)
    user.update!(role: :super_admin)
    Setting.stubs(:brand_fetch_client_id).returns(nil)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    merchant = user.family.merchants.create!(name: "Linear Studio", website_url: "linear.app")
    url = "https://media.brand.dev/00000000-0000-4000-8000-000000000000.png"
    ContextMerchantIconClient.any_instance.expects(:fetch).with("linear.app", "test-only").once.returns(url)
    login_as user

    with_self_hosting do
      with_env_overrides("CONTEXT_DEV_API_KEY" => "test-only") do
        visit family_merchants_path
        within "tr", text: merchant.name do
          find("[data-DS--menu-target='button']").click
        end
        click_on I18n.t("family_merchants.family_merchant.find_icon")
        within "dialog[open]" do
          assert_text I18n.t("merchant_context_icons.new.disclosure", domain: "linear.app")
          assert_nil merchant.reload.logo_url
          click_button I18n.t("merchant_context_icons.new.submit")
        end

        assert_no_selector "dialog[open]"
        within "tr", text: merchant.name do
          assert_selector "[data-context-icon]", text: "L"
          assert_no_selector "[data-context-icon] img", visible: :all
        end
        visit merchant_path(merchant)
        assert_selector "header [data-context-icon]", text: "L"
        assert_no_selector "header [data-context-icon] img", visible: :all
        assert_equal url, merchant.reload.logo_url
        assert_not merchant.logo.attached?
      end
    end
  ensure
    if blocked
      browser.execute_cdp("Network.setBlockedURLs", urls: [])
      browser.execute_cdp("Network.disable")
    end
  end
end
