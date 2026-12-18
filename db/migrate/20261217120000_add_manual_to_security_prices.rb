# Marks the closes a user entered by hand, so they can still be told from a
# provider's once a provider prices the security. Nothing records where a
# stored price came from, so only a security with no sign of a provider is
# marked: offline with no reason and no assigned provider (see
# Security#untracked?), no recorded start of a provider's history, and no
# carried-forward or provisional price, which only a provider's import writes.
# Ambiguous rows stay unmarked and are replaced as a provider's would be.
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
        AND securities.first_provider_price_on IS NULL
        AND NOT EXISTS (
          SELECT 1 FROM security_prices filled
          WHERE filled.security_id = securities.id
            AND (filled.carried_forward OR filled.provisional)
        )
    SQL
  end

  def down
    remove_column :security_prices, :manual
  end
end
