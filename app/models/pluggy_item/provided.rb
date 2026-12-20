# frozen_string_literal: true

module PluggyItem::Provided
  extend ActiveSupport::Concern

  def pluggy_provider
    PluggyItem::Provider.new(self)
  end
end
