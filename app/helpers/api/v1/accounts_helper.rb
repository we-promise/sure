# frozen_string_literal: true

module Api::V1::AccountsHelper
  # Account#logo_url for API clients: a stored logo requires the same API
  # credentials as its account instead of a browser session. The endpoint
  # refuses other types, which logos stored before the upload check can have.
  def api_account_logo_url(account)
    blob = account.shown_logo_blob

    if blob&.content_type.in?(Account::LOGO_CONTENT_TYPES)
      logo_api_v1_account_url(account, v: blob.checksum)
    else
      account.fallback_logo_url
    end
  end
end
