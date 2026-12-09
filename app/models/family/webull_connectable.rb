module Family::WebullConnectable
  extend ActiveSupport::Concern

  included do
    has_many :webull_items, dependent: :destroy
  end

  def can_connect_webull?
    true
  end

  def create_webull_item!(app_key:, app_secret:, item_name: nil)
    webull_item = webull_items.create!(
      name: item_name.presence || I18n.t("webull_items.default_connection_name"),
      app_key: app_key,
      app_secret: app_secret
    )

    webull_item.sync_later

    webull_item
  end

  def has_webull_credentials?
    webull_items.active.with_credentials.exists?
  end
end
