# frozen_string_literal: true

module Api::V1::MerchantsHelper
  # Uploaded logos require the same API credentials as their merchant.
  def api_merchant_logo_url(merchant)
    # Transferred accounts can still reference merchants in their former family.
    return nil if merchant.is_a?(FamilyMerchant) && merchant.family_id != Current.family&.id

    if (blob = merchant.logo.blob)
      logo_api_v1_merchant_url(merchant, v: blob.checksum)
    else
      Setting.transform_brand_fetch_url(merchant[:logo_url]).presence
    end
  end
end
