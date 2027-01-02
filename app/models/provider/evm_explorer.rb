# frozen_string_literal: true

# The contract an EVM data source fulfils, so Onchain::EvmAdapter can use a
# keyless public indexer or a keyed one without changing.
#
# Amounts are returned in each token's smallest unit ("raw"), as strings or
# integers, because that is what every explorer reports and the only lossless
# form; the adapter scales them by the token's decimals.
module Provider::EvmExplorer
  # Whether this address is worth tracking on this chain.
  #
  # MUST cost at most one request and MUST NOT read paginated transfer history:
  # this is called once per candidate network every time someone pastes a 0x
  # address, so a history walk here would turn linking into dozens of requests.
  # The one exception is an API with no endpoint reporting both the coin and the
  # tokens (Provider::Routescan, Provider::Etherscan), which may ask for the
  # tokens when the coin balance is zero.
  # @return [Boolean]
  def has_activity?(_address)
    raise NotImplementedError, "#{self.class} must implement #has_activity?"
  end

  # @return [String, Integer] native coin balance in wei
  def native_balance(_address)
    raise NotImplementedError, "#{self.class} must implement #native_balance"
  end

  # @return [Array<Hash>] { contract:, symbol:, name:, decimals:, raw_amount: }
  def token_balances(_address)
    raise NotImplementedError, "#{self.class} must implement #token_balances"
  end

  # True when #token_balances stopped before the end of the address's token
  # list, so a token missing from it may still be held. A backend whose token
  # list always comes back whole keeps this default.
  # @return [Boolean]
  def token_list_truncated
    false
  end

  # Whether #token_balances carries the source's own USD price (`rate`). When it
  # does not, the adapter asks the price source instead.
  # @return [Boolean]
  def reports_prices?
    true
  end

  # Signed transfers, native and ERC-20 together. Positive raw_amount means the
  # address received; negative means it sent. `contract` is nil for the native
  # coin.
  # @return [Array<Hash>] { external_id:, contract:, symbol:, decimals:, raw_amount:, timestamp: }
  def transfers(_address)
    raise NotImplementedError, "#{self.class} must implement #transfers"
  end
end
