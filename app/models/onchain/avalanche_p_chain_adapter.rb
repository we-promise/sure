# frozen_string_literal: true

# Avalanche's P-Chain, read from a single address. This is where AVAX
# staking/delegation actually happens — the P-Chain is not EVM-compatible and
# shares nothing with the `avalanche` C-Chain EVM network. See
# Provider::AvalanchePChain for the API this reads.
#
# P-Chain has no token concept in this app's asset model (no erc20/spl
# equivalent), so — like Bitcoin — only a native AVAX quantity is reported:
# every AVAX bucket the Data API reports for the address — spendable, bonded
# in an active validation/delegation, locked or pending — so a delegator's
# total shows correctly whether or not their stake is active right now.
#
# History: movements are not implemented — this adapter reports balance only
# and marks history as truncated, the same degrade path
# Onchain::ChainAdapter#best_effort_movements exists for.
class Onchain::AvalanchePChainAdapter
  include Onchain::ChainAdapter

  NANO_AVAX_PER_AVAX = 1_000_000_000.to_d

  # AVAX's asset ID on mainnet; the symbol alone is not unique on the P-Chain.
  AVAX_ASSET_ID = "FvwEAhmxKfeiG8SnEvq42hc6whRyY3EFYAvebMqDNDGCgxN5Z"

  # Avalanche's own bech32 variant: "P-avax1" + a 20-byte hash. Same relaxed
  # length range as Onchain::BitcoinAdapter's BECH32_PATTERN (checksum isn't
  # verified here either) and the same excluded characters (bech32 drops
  # 1, b, i, o from the data part).
  #
  # "P-" is Avalanche's own chain-context prefix, not part of the address's
  # cryptographic data - the same bech32 payload is shared with the X-Chain
  # (prefixed "X-" there), so many wallets/explorers display or export the
  # bare "avax1..." form with no chain prefix at all. The prefix is optional
  # here for exactly that reason; canonical_address below always adds it
  # back, since the provider's RPC calls require it to know which chain to
  # query, and dedupe needs one spelling regardless of how a user pastes it.
  ADDRESS_PATTERN = /\A(?:P-)?avax1[ac-hj-np-z02-9]{20,60}\z/i

  def initialize(credentials: {})
    @credentials = credentials
  end

  def valid_address?(address)
    ADDRESS_PATTERN.match?(address.to_s.strip)
  end

  # Bech32 is case-insensitive and canonically lowercase, but the "P-"
  # chain-context prefix is not part of the bech32 payload: it is Avalanche's
  # chain alias, which its node only registers in uppercase. Stored addresses
  # keep one spelling, "P-" plus the lowercased payload, so a wallet pasted in
  # any style dedupes against the one already tracked. The Data API takes the
  # bare payload, so the prefix is dropped only for the request.
  def canonical_address(address)
    value = address.to_s.strip.downcase
    bech32_payload = value.delete_prefix("p-")
    "P-#{bech32_payload}"
  end

  def fetch_snapshot(address)
    raise Onchain::Chains::Error, "Invalid Avalanche P-Chain address" unless valid_address?(address)

    wrap_provider_errors do
      quantity = total_avax(address)

      Onchain::Snapshot.new(
        assets: [ definition.native_asset(quantity: quantity) ],
        movements: [],
        history_truncated: true
      )
    end
  end

  def provider_error_classes
    [ Provider::AvalanchePChain::RateLimitError, Provider::AvalanchePChain::Error ]
  end

  private
    attr_reader :credentials

    def definition
      Onchain::Chains.find!(Onchain::Chains::AVALANCHE_P)
    end

    def provider
      @provider ||= Provider::AvalanchePChain.new
    end

    # The buckets are disjoint, so their sum counts nothing twice. Only AVAX
    # is counted: the P-Chain can hold other assets, which have no price here.
    def total_avax(address)
      balances = provider.get_balances(address.delete_prefix("P-"))

      nano = balances.values.sum(0.to_d) do |bucket|
        next 0.to_d unless bucket.is_a?(Array)

        bucket.sum(0.to_d) do |entry|
          raise Provider::AvalanchePChain::ApiError, "Avalanche Data API returned a malformed balance" unless entry.is_a?(Hash)
          next 0.to_d unless entry["assetId"] == AVAX_ASSET_ID

          nano_avax(entry["amount"])
        end
      end

      nano / NANO_AVAX_PER_AVAX
    end

    # A missing amount must fail the sync, not read as zero.
    def nano_avax(amount)
      raise Provider::AvalanchePChain::ApiError, "Avalanche Data API returned a malformed amount" unless amount.is_a?(String) && amount.match?(/\A\d+\z/)

      amount.to_d
    end
end
