module Family::PluggyConnectable
  extend ActiveSupport::Concern

  included do
    has_many :pluggy_items, dependent: :destroy
  end

  # Each connection carries its own Pluggy client id and secret.
  def can_connect_pluggy?
    true
  end
end
