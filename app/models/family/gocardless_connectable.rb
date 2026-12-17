module Family::GocardlessConnectable
  extend ActiveSupport::Concern

  included do
    has_many :gocardless_items, dependent: :destroy
  end

  def can_connect_gocardless?
    # Families can configure their own Gocardless credentials
    true
  end

  def has_gocardless_credentials?
    gocardless_items.where.not(secret_id: nil).exists?
  end
end
