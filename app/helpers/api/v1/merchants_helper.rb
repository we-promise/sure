# frozen_string_literal: true

module Api::V1::MerchantsHelper
  # Uploaded logos require the same API credentials as their merchant.
  def api_merchant_logo_url(merchant)
    if merchant.logo.attached?
      logo_api_v1_merchant_url(merchant, v: merchant.logo.blob.checksum)
    else
      Setting.transform_brand_fetch_url(merchant.logo_url).presence
    end
  end
end
