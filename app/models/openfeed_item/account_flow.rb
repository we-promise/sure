# frozen_string_literal: true

class OpenfeedItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[client_id]
  end
end
