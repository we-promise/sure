# BNB Smart Chain is read through NodeReal, which has no keyless tier: a family
# that tracks a BSC wallet supplies its own key, encrypted like the Etherscan
# one.
class AddNoderealApiKeyToOnchainWalletItems < ActiveRecord::Migration[8.1]
  def change
    add_column :onchain_wallet_items, :nodereal_api_key, :text
  end
end
