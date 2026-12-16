require "test_helper"

class PurchaseInboxTest < ActiveSupport::TestCase
  test "no shop is allowed at a plus address until one is set" do
    Setting.where(var: "purchase_inbox_shop_domains").delete_all
    Setting.clear_cache

    assert_equal [], PurchaseInbox.config.shop_domains
  end
end
