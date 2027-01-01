# frozen_string_literal: true

module OpenBankingIoItem::Provided
  extend ActiveSupport::Concern

  def open_banking_io_provider
    Provider::OpenBankingIo.new(api_key: api_key, private_key: private_key, private_key_v3: private_key_v3, key_user: key_user)
  end
end
