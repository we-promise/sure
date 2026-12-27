require "test_helper"

class FamilyMerchant::ContextIconTest < ActiveSupport::TestCase
  ICON = "https://media.brand.dev/00000000-0000-4000-8000-000000000000.png"

  setup do
    Setting.stubs(:brand_fetch_client_id).returns(nil)
    @merchant = merchants(:netflix)
    @merchant.update!(website_url: "linear.app", logo_url: nil)
    @icon = FamilyMerchant::ContextIcon.new(@merchant)
  end

  test "only accepts public registrable domains without personal website data" do
    %w[localhost user@example.com 127.0.0.1 store.internal host.local host.invalid bank.example
       192.168.1.1/path https://linear.app/order/123 linear.app?customer=123
       linear.app:443 a..com account.linear.app co.uk].each do |site|
      @merchant.website_url = site
      assert_nil @icon.domain, site
    end
    @merchant.website_url = "https://WWW.LINEAR.APP/"
    assert_equal "linear.app", @icon.domain
  end

  test "discard results if the website changes while the request is running" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    FamilyMerchant::ContextIcon.stubs(:enabled?).returns(true)
    ContextMerchantIconClient.any_instance.stubs(:fetch).returns(ICON)
    # A stale page still has the old website in memory.
    FamilyMerchant.find(@merchant.id).update!(website_url: "example.org")
    with_env_overrides("CONTEXT_DEV_API_KEY" => "test-only") do
      assert_equal :unavailable, @icon.apply("linear.app")
      assert_nil @merchant.reload.logo_url
    end
  end

  test "changing the website clears a Context icon but preserves unrelated links" do
    @merchant.update!(logo_url: ICON)
    @merchant.update!(website_url: "other.com")
    assert_nil @merchant.reload.logo_url
    @merchant.update!(logo_url: "https://example.org/logo.png")
    @merchant.update!(website_url: "another.com")
    assert_equal "https://example.org/logo.png", @merchant.reload.logo_url
  end
end
