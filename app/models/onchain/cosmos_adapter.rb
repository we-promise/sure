# frozen_string_literal: true

# Any Cosmos SDK chain's native coin: spendable, staked, unbonding and unclaimed
# staking rewards. What tells one chain from another — bech32 prefix, denom,
# decimals, REST node — is data from Onchain::Chains::COSMOS_SDK. Public nodes do
# not index transactions, so only the balance is read.
class Onchain::CosmosAdapter
  include Onchain::ChainAdapter

  # Bech32 data characters exclude 1, b, i and o.
  BECH32_DATA = "[ac-hj-np-z02-9]"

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
      Onchain::Snapshot.new(
        assets: [ definition.native_asset(quantity: balance_of(address)) ],
        movements: []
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

    def balance_of(address)
      spendable = base_units(provider.balance(address, denom))
      staked = provider.delegations(address).sum { |delegation| base_units(delegation.dig("balance", "amount")) }
      unbonding = provider.unbonding_delegations(address).sum do |validator|
        Array(validator["entries"]).sum { |entry| base_units(entry["balance"]) }
      end

      (spendable + staked + unbonding + unclaimed_rewards(address)) / base_units_per_coin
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
