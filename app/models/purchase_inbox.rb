# The order mailbox: one mailbox per instance that family members forward shop order emails to.
# Settings live in Setting (purchase_inbox_*), edited on the order mailbox settings page.
module PurchaseInbox
  # username is the mailbox's own address, which plus tags are added to.
  Config = Data.define(:username, :shop_domains, :authserv_id, :require_sender_auth)

  module_function

  def config
    Config.new(
      username: Setting.purchase_inbox_username,
      shop_domains: Array(Setting.purchase_inbox_shop_domains).map { _1.to_s.strip.downcase }.compact_blank,
      authserv_id: Setting.purchase_inbox_authserv_id.to_s.strip.downcase.presence,
      require_sender_auth: Setting.purchase_inbox_require_sender_auth
    )
  end
end
