module Family::OpenfeedConnectable
  extend ActiveSupport::Concern

  included do
    has_many :openfeed_items, dependent: :destroy
  end

  def can_connect_openfeed?
    openfeed_items.syncable.exists?
  end
end
