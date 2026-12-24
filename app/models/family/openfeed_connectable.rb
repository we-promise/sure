module Family::OpenfeedConnectable
  extend ActiveSupport::Concern

  included do
    has_many :openfeed_items, dependent: :destroy
  end
end
