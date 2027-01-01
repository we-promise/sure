# frozen_string_literal: true

module RedbarkItem::Provided
  extend ActiveSupport::Concern

  def redbark_provider
    return nil unless credentials_configured?

    client = redbark_api_version == "v2" ? Provider::Redbark::V2 : Provider::Redbark
    client.new(api_key: api_key)
  end

  def redbark_api_version
    Rails.configuration.x.redbark.api_version
  end

  # An import from before the version was recorded used v1.
  def last_import_api_version
    raw_payload.to_h.fetch("api_version", "v1")
  end

  # The v2 client turns Redbark's ids into the v1 ones Sure stores, by an
  # encoding Redbark doesn't document. If that changed, every stored account
  # would look removed and be pruned or added again. So the first read under
  # another version than the last import's has to recognise at least one.
  # Later reads don't: reconnecting a bank can replace every account.
  def verify_redbark_accounts_recognised!(accounts_data)
    return if last_import_api_version == redbark_api_version

    stored_ids = redbark_accounts.pluck(:redbark_account_id).compact
    return if stored_ids.empty? || accounts_data.empty? || stored_ids.intersect?(accounts_data.map { |account| account[:id].to_s })

    raise Provider::Redbark::Error.new(I18n.t("redbark_items.errors.accounts_not_recognised"), :accounts_changed)
  end

  # Returns credentials hash for API calls that need them passed explicitly
  def redbark_credentials
    return nil unless credentials_configured?

    {
      api_key: api_key
    }
  end
end
