# frozen_string_literal: true

module Family::CoverflexConnectable
  extend ActiveSupport::Concern

  included do
    has_many :coverflex_items, dependent: :destroy
  end

  def can_connect_coverflex?
    true
  end
end
