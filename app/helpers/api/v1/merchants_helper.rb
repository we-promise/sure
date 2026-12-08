# frozen_string_literal: true

module Api::V1::MerchantsHelper
  # Uploaded logos need an absolute, signed URL for clients outside the web app.
  def api_merchant_logo_url(merchant)
    if merchant.logo.attached?
      rails_representation_url(merchant.logo.variant(:small))
    else
      Setting.transform_brand_fetch_url(merchant.logo_url).presence
    end
  end
end
