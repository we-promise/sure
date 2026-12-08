# frozen_string_literal: true

module Api::V1::MerchantsHelper
  # The media URL is a short-lived capability, not a browser-session route.
  def api_merchant_logo_url(merchant)
    if merchant.logo.attached?
      merchant_logo_url(token: merchant.logo_access_token)
    else
      Setting.transform_brand_fetch_url(merchant.logo_url).presence
    end
  end
end
