# frozen_string_literal: true

module Api::V1::AccountsHelper
  # Account#logo_url for API clients: a stored logo requires the same API
  # credentials as its account instead of a browser session.
  def api_account_logo_url(account)
    if (blob = account.shown_logo_blob)
      logo_api_v1_account_url(account, v: blob.checksum)
    else
      account.fallback_logo_url
    end
  end
end
