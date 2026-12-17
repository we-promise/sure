# frozen_string_literal: true

# One asset held by an address on a chain, normalised so that nothing
# downstream of a chain adapter needs to know which chain produced it.
#
# `kind` is the asset identity model, not the chain: "native" assets are
# identified by their address alone, token kinds ("erc20", "spl") by their
# contract/mint. It is what the partial unique indexes on
# onchain_wallet_accounts key off.
module Onchain
  Asset = Data.define(:kind, :symbol, :name, :decimals, :quantity, :contract, :notable, :usd_price) do
    # `notable` means the data source treats this as a real asset the holder
    # probably cares about: a priced holding worth more than dust on an EVM
    # indexer, a place on Solana's verified token list. Anyone can mint a token
    # with a plausible three-letter symbol, so the symbol itself says nothing —
    # this is what separates an asset from an airdrop.
    #
    # `usd_price` is the price of one unit in USD as reported by the data source
    # itself (e.g. Blockscout's exchange_rate), or nil. It is only a fallback for
    # assets the market data provider cannot quote; see
    # OnchainWalletAccount::Processor#record_indexer_price.
    def initialize(kind:, symbol:, name:, decimals:, quantity:, contract:, notable: false, usd_price: nil)
      super
    end

    def self.native(symbol:, name:, decimals:, quantity:, usd_price: nil)
      new(
        kind: Onchain::Chains::NATIVE_KIND,
        symbol: symbol,
        name: name,
        decimals: decimals,
        quantity: quantity,
        contract: nil,
        notable: true,
        usd_price: usd_price
      )
    end

    def self.token(kind:, symbol:, name:, decimals:, quantity:, contract:, notable: false, usd_price: nil)
      new(
        kind: kind,
        symbol: symbol,
        name: name,
        decimals: decimals,
        quantity: quantity,
        contract: contract,
        notable: notable,
        usd_price: usd_price
      )
    end

    def notable?
      notable == true
    end

    def native?
      kind == Onchain::Chains::NATIVE_KIND
    end

    # The identity form of the contract, folded to lower case only for the kinds
    # where case carries no meaning. See
    # Onchain::Chains::CASE_INSENSITIVE_CONTRACT_KINDS.
    def contract_key
      value = contract.presence
      return nil if value.nil?

      Onchain::Chains.contract_case_sensitive?(kind) ? value : value.downcase
    end
  end
end
