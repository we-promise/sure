# frozen_string_literal: true

module Family::OpenBankingIoConnectable
  extend ActiveSupport::Concern

  included do
    has_many :open_banking_io_items, dependent: :destroy
  end
end
