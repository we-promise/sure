# frozen_string_literal: true

# Any Cosmos SDK chain's native coin — spendable, staked, unbonding and
# unclaimed staking rewards — and the IBC tokens in IBC_TOKENS. What tells one
# chain from another — bech32 prefix, denom, decimals, REST node — is data from
# Onchain::Chains::COSMOS_SDK. Public nodes do not index transactions, so only
# balances are read.
class Onchain::CosmosAdapter
  include Onchain::ChainAdapter

  # Bech32 data characters exclude 1, b, i and o.
  BECH32_DATA = "[ac-hj-np-z02-9]"

  # IBC tokens worth tracking, by the base denom their trace leads back to. An
  # ibc/<hash> denom names nothing until its trace is read, anyone can send one,
  # and the node knows no symbol or decimals for it — so a token is included
  # only when its base denom is one Sure can name and price.
  IBC_TOKENS = {
    "uusdc" => { symbol: "USDC", name: "USD Coin", decimals: 6 }
  }.freeze
  IBC_PREFIX = "ibc/"
  # Traces never change, so each is read from the node once.
  IBC_TRACE_CACHE_TTL = 30.days

  def initialize(chain:, prefix:, denom:, decimals:, rest_url:, rest_url_env:, credentials: {})
    @chain = chain
    @denom = denom
    @base_units_per_coin = 10.to_d**decimals
    @rest_url = rest_url
    @rest_url_env = rest_url_env
    @credentials = credentials
    # Bech32 account address: a 20-byte key (38 characters) or a 32-byte module or
    # interchain account (58). Injective derives its 20 bytes from an Ethereum
    # key, but encodes them the same way.
    @address_pattern = /\A#{Regexp.escape(prefix)}1(?:#{BECH32_DATA}{38}|#{BECH32_DATA}{58})\z/i
  end

  def valid_address?(address)
    address_pattern.match?(address.to_s.strip)
  end

  # Bech32 is case-insensitive and canonically lowercase.
  def canonical_address(address)
    address.to_s.strip.downcase
  end

  def fetch_snapshot(address)
    raise Onchain::Chains::Error, invalid_address_message unless valid_address?(address)

    wrap_provider_errors do
      coins = provider.balances(address)

      Onchain::Snapshot.new(
        assets: [ definition.native_asset(quantity: balance_of(address, coins)), *ibc_assets(coins) ],
        movements: [],
        assets_truncated: @assets_truncated
      )
    rescue Provider::CosmosRest::InvalidAddressError
      raise Onchain::Chains::Error, invalid_address_message
    end
  end

  def provider_error_classes
    [ Provider::CosmosRest::RateLimitError, Provider::CosmosRest::Error ]
  end

  private
    attr_reader :chain, :denom, :base_units_per_coin, :rest_url, :rest_url_env, :credentials, :address_pattern

    def definition
      Onchain::Chains.find!(chain)
    end

    def invalid_address_message
      "Invalid #{definition.native.name} address"
    end

    def provider
      @provider ||= Provider::CosmosRest.new(base_url: ENV[rest_url_env].presence || rest_url)
    end

    def balance_of(address, coins)
      spendable = coins.sum { |coin| coin_of?(coin, denom) ? base_units(coin["amount"]) : 0.to_d }
      staked = provider.delegations(address).sum { |delegation| base_units(delegation.dig("balance", "amount")) }
      unbonding = provider.unbonding_delegations(address).sum do |validator|
        Array(validator["entries"]).sum { |entry| base_units(entry["balance"]) }
      end

      (spendable + staked + unbonding + unclaimed_rewards(address)) / base_units_per_coin
    end

    def coin_of?(coin, wanted)
      coin.is_a?(Hash) && coin["denom"] == wanted
    end

    # Each IBC denom costs one trace lookup the first time it is seen, so only
    # the asset budget's worth are looked up.
    def ibc_assets(coins)
      bridged = coins.select { |coin| coin.is_a?(Hash) && coin["denom"].to_s.start_with?(IBC_PREFIX) && base_units(coin["amount"]).positive? }
      looked_up = bridged.sort_by { |coin| coin["denom"] }.first(Onchain::AssetBudget.tokens)
      @assets_truncated = bridged.size > looked_up.size

      looked_up.filter_map do |coin|
        trace = ibc_trace(coin["denom"].delete_prefix(IBC_PREFIX))
        token = IBC_TOKENS[trace&.dig(:base_denom)]
        next if token.nil?

        definition.token_asset(
          symbol: token[:symbol],
          name: token[:name],
          decimals: token[:decimals],
          quantity: base_units(coin["amount"]) / (10.to_d**token[:decimals]),
          contract: coin["denom"],
          # One hop is how a token arrives from the chain that issues it, as USDC
          # does from Noble. A token routed through other chains is still
          # listed, but left unticked.
          notable: trace[:path].split("/").size == 2
        )
      end
    end

    def ibc_trace(hash)
      Rails.cache.fetch([ "onchain_ibc_trace", chain, hash ], expires_in: IBC_TRACE_CACHE_TTL) do
        provider.ibc_denom(hash)
      end
    end

    # Rewards are claimable coins the holder owns, so they belong in the balance.
    # The node reports them as decimal coins (18 places); fractions of a base
    # unit cannot be withdrawn and are dropped. Rewards paid in other denoms
    # (IBC tokens) are not the native coin and are left out.
    def unclaimed_rewards(address)
      provider.delegation_rewards(address).sum do |coin|
        next 0.to_d unless coin.is_a?(Hash) && coin["denom"] == denom

        decimal_base_units(coin["amount"]).floor
      end
    end

    def decimal_base_units(amount)
      raise Provider::CosmosRest::ApiError, "Cosmos REST returned a malformed amount" unless amount.is_a?(String) && amount.match?(/\A\d+(\.\d+)?\z/)

      amount.to_d
    end

    # A missing amount must fail the sync, not read as zero.
    def base_units(amount)
      raise Provider::CosmosRest::ApiError, "Cosmos REST returned a malformed amount" unless amount.is_a?(String) && amount.match?(/\A\d+\z/)

      amount.to_d
    end
end
