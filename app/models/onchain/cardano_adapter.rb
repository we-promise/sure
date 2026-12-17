# frozen_string_literal: true

# Cardano ADA, read from Koios at the level of the stake account: the UTxOs of
# every address sharing the wallet's stake key plus rewards not yet withdrawn.
# Delegated ADA never leaves those UTxOs, so it is counted once. Native tokens
# have no identity model in the schema and transfer history would need one
# request per transaction, so only the ADA balance is read.
class Onchain::CardanoAdapter
  include Onchain::ChainAdapter

  LOVELACE_PER_ADA = 1_000_000.to_d

  def initialize(credentials: {})
    @credentials = credentials
  end

  def valid_address?(address)
    Onchain::CardanoAddress.parse(address).present?
  end

  # A base address resolves to its stake address, so two receive addresses of
  # one wallet cannot become two wallets counting the same ADA twice.
  def canonical_address(address)
    parsed = Onchain::CardanoAddress.parse(address)
    parsed ? parsed.account_address : address.to_s.strip
  end

  def fetch_snapshot(address)
    parsed = Onchain::CardanoAddress.parse(address)
    raise Onchain::Chains::Error, "Invalid Cardano address" if parsed.nil?

    wrap_provider_errors do
      account = parsed.account_address
      lovelace = account.start_with?("stake1") ? provider.account_balance(account) : provider.address_balance(account)

      Onchain::Snapshot.new(
        assets: [ definition.native_asset(quantity: (lovelace || "0").to_d / LOVELACE_PER_ADA) ],
        movements: []
      )
    rescue Provider::Koios::InvalidAddressError
      raise Onchain::Chains::Error, "Invalid Cardano address"
    end
  end

  def provider_error_classes
    [ Provider::Koios::RateLimitError, Provider::Koios::Error ]
  end

  private
    attr_reader :credentials

    def definition
      Onchain::Chains.find!(Onchain::Chains::CARDANO)
    end

    def provider
      @provider ||= Provider::Koios.new
    end
end
