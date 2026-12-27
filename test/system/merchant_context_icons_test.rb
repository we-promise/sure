require "application_system_test_case"

class MerchantContextIconsTest < ApplicationSystemTestCase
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
end
