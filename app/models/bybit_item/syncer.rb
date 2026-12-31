# frozen_string_literal: true

class BybitItem::Syncer < ProviderItem::Syncer
  # The kit counts transactions; an exchange's history is trades too.
  def perform_sync(sync)
    super

    account_ids = provider_item.accounts.visible.ids
    collect_trades_stats(sync, account_ids: account_ids, source: provider_key) if account_ids.any?
  end

  private

    def credentials_error?(error)
      error.is_a?(Provider::Bybit::AuthenticationError)
    end
end
