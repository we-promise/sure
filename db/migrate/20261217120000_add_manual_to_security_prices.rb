# Marks the closes a user entered by hand, so they can still be told from a
# provider's once a provider prices the security. Those already stored can be
# proven only while no provider has priced the security (offline, with no
# reason and no assigned provider; see Security#untracked?). Closes entered
# before a provider took over look like its own, so they stay unmarked.
class AddManualToSecurityPrices < ActiveRecord::Migration[8.1]
  def up
    add_column :security_prices, :manual, :boolean, default: false, null: false, if_not_exists: true

    execute <<~SQL
      UPDATE security_prices
      SET manual = true
      FROM securities
      WHERE securities.id = security_prices.security_id
        AND securities.offline
        AND COALESCE(securities.offline_reason, '') = ''
        AND COALESCE(securities.price_provider, '') = ''
        AND NOT security_prices.carried_forward
        AND NOT security_prices.provisional
    SQL
  end

  def down
    remove_column :security_prices, :manual
  end
end
