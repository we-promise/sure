# frozen_string_literal: true

module Family::BybitConnectable
  extend ActiveSupport::Concern

  included do
    has_many :bybit_items, dependent: :destroy
  end

  def can_connect_bybit?
    true
  end
end
