# frozen_string_literal: true

# IBC tokens on Cosmos SDK chains are identified by their ibc/<hash> denom, which
# is stored as the contract. Like every token kind, the kind needs its own
# partial unique index and a place in the known-kinds constraint.
class AddIbcAssetKindToOnchainWalletAccounts < ActiveRecord::Migration[8.1]
  def change
    remove_check_constraint :onchain_wallet_accounts,
                            "asset_kind IN ('native', 'erc20', 'spl')",
                            name: "chk_onchain_wallet_accounts_known_asset_kind"
    add_check_constraint :onchain_wallet_accounts,
                         "asset_kind IN ('native', 'erc20', 'spl', 'ibc')",
                         name: "chk_onchain_wallet_accounts_known_asset_kind"

    add_index :onchain_wallet_accounts,
              [ :onchain_wallet_item_id, :chain, :wallet_address, :contract_address ],
              unique: true,
              where: "asset_kind = 'ibc'",
              name: "index_onchain_wallet_accounts_unique_ibc"
  end
end
