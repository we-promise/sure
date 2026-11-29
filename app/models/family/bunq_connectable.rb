module Family::BunqConnectable
  extend ActiveSupport::Concern

  included do
    has_many :bunq_items, dependent: :destroy
  end

  def can_connect_bunq?
    # Families can configure their own Bunq credentials
    true
  end

  def create_bunq_item!(api_key:, api_base_url: nil, item_name: nil, sync_start_date: nil)
    bunq_item = bunq_items.create!(
      name: item_name || "Bunq Connection",
      api_key: api_key,
      api_base_url: api_base_url,
      sync_start_date: sync_start_date
    )

    # Discovery is a sync: the account list the setup wizard shows only exists once a
    # sync has fetched the monetary accounts from bunq.
    bunq_item.sync_later

    bunq_item
  end

  def has_bunq_credentials?
    bunq_items.where.not(api_key: nil).exists?
  end
end
