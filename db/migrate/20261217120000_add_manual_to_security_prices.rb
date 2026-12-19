# Marks the closes a user enters by hand, so they can still be told from a
# provider's once a provider prices the security. Nothing records where a
# price stored before this column came from: even a security no provider
# tracks now may hold a quote a provider gave it earlier. So none is marked,
# and a provider switch replaces them as it does a provider's.
class AddManualToSecurityPrices < ActiveRecord::Migration[8.1]
  def change
    add_column :security_prices, :manual, :boolean, default: false, null: false
  end
end
