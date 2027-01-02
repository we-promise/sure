# frozen_string_literal: true

module BybitItem::Provided
  extend ActiveSupport::Concern

  def bybit_provider
    return nil unless credentials_configured?

    Provider::Bybit.new(api_key: api_key.to_s.strip, api_secret: api_secret.to_s.strip, region: region)
  end
end
