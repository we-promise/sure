# frozen_string_literal: true

# The single source of truth for which chains exist.
#
# Address validation, native asset metadata and which adapter to instantiate
# all live here. No other file in app/ may name a chain: everything downstream
# receives an Onchain::Snapshot and works the same for every chain. Adding a
# chain means adding one entry to BUILTIN and one adapter.
module Onchain
  module Chains
    Error = Class.new(StandardError)
    UnknownChainError = Class.new(Error)
    # A chain's data source refused or could not answer. Adapters translate
    # whatever their explorer raises into these, so callers — the controller
    # above all — never need to know one chain's error types from another's.
    UnreachableError = Class.new(Error)
    RateLimitedError = Class.new(Error)

    # Assets identified by their address alone.
    NATIVE_KIND = "native"

    # Token identity models that the schema has a partial unique index for
    # (see CreateOnchainWalletItemsAndAccounts). Registering a chain whose
    # tokens don't fit one of these would silently lose DB-level uniqueness,
    # so `register` refuses it.
    INDEXED_TOKEN_KINDS = %w[erc20 spl].freeze

    # Token kinds whose contract identifier carries no case: an EVM contract is
    # hex, so 0xAbC and 0xabc are one token. An SPL mint is a Base58 public key
    # where case is part of the value — downcasing one corrupts it, and two
    # distinct mints can collide once folded.
    CASE_INSENSITIVE_CONTRACT_KINDS = %w[erc20].freeze

    NativeAsset = Data.define(:symbol, :name, :decimals)

    # `detectable: false` keeps a chain out of address auto-detection: it is
    # only linked when the user picks it. For chains that share an address
    # format with an ordinary wallet chain, where probing both on every paste
    # would turn each plain wallet into a question.
    Definition = Data.define(:key, :native, :token_kind, :adapter_class_name, :adapter_options, :detectable) do
      def initialize(detectable: true, **attributes)
        super
      end

      def label
        I18n.t("onchain.chains.#{key}", default: key.to_s.titleize)
      end

      def adapter(credentials: {})
        adapter_class_name.constantize.new(**adapter_options, credentials: credentials)
      end

      def supports_tokens?
        token_kind.present?
      end

      def asset_kinds
        [ NATIVE_KIND, token_kind ].compact
      end

      def native_asset(quantity:)
        Onchain::Asset.native(
          symbol: native.symbol,
          name: native.name,
          decimals: native.decimals,
          quantity: quantity
        )
      end

      def token_asset(symbol:, name:, decimals:, quantity:, contract:, notable: false, usd_price: nil)
        raise Error, "#{key} does not support tokens" unless supports_tokens?

        Onchain::Asset.token(
          kind: token_kind,
          symbol: symbol,
          name: name,
          decimals: decimals,
          quantity: quantity,
          contract: contract,
          notable: notable,
          usd_price: usd_price
        )
      end
    end

    BITCOIN = "bitcoin"

    ETHEREUM = "ethereum"

    # Every EVM network shares one adapter; what makes them different is data.
    # `etherscan_chain_id` is set only where a family-supplied Etherscan key is
    # accepted, which today is Ethereum alone. `explorer_backend` names the
    # keyless data source when it is not Blockscout.
    EVM = [
      { key: ETHEREUM, symbol: "ETH",  name: "Ethereum", explorer_url: "https://eth.blockscout.com",      etherscan_chain_id: "1" },
      { key: "base",     symbol: "ETH",  name: "Ethereum", explorer_url: "https://base.blockscout.com" },
      { key: "arbitrum", symbol: "ETH",  name: "Ethereum", explorer_url: "https://arbitrum.blockscout.com" },
      { key: "optimism", symbol: "ETH",  name: "Ethereum", explorer_url: "https://optimism.blockscout.com" },
      { key: "polygon",  symbol: "POL",  name: "Polygon",  explorer_url: "https://polygon.blockscout.com" },
      { key: "gnosis",   symbol: "XDAI", name: "xDai",     explorer_url: "https://gnosis.blockscout.com" },
      { key: "avalanche", symbol: "AVAX", name: "Avalanche", explorer_url: "https://api.routescan.io/v2/network/mainnet/evm/43114", explorer_backend: "routescan" }
    ].freeze

    SOLANA = "solana"

    COSMOS = "cosmos"

    # Cosmos SDK chains share one adapter too. Each reads its own public REST
    # (LCD) node, overridable per chain, and is told apart by its bech32 prefix
    # alone, so detection never needs a request. `decimals` is the exponent of
    # the base denom: 6 for most chains, 18 where the denom is an "atto" unit.
    COSMOS_SDK = [
      { key: COSMOS,      prefix: "cosmos",   denom: "uatom",  decimals: 6,  symbol: "ATOM", name: "Cosmos Hub",
        rest_url: "https://cosmos-rest.publicnode.com",    rest_url_env: "COSMOS_REST_URL" },
      { key: "osmosis",   prefix: "osmo",     denom: "uosmo",  decimals: 6,  symbol: "OSMO", name: "Osmosis",
        rest_url: "https://osmosis-rest.publicnode.com",   rest_url_env: "OSMOSIS_REST_URL" },
      { key: "injective", prefix: "inj",      denom: "inj",    decimals: 18, symbol: "INJ",  name: "Injective",
        rest_url: "https://injective-rest.publicnode.com", rest_url_env: "INJECTIVE_REST_URL" },
      { key: "dydx",      prefix: "dydx",     denom: "adydx",  decimals: 18, symbol: "DYDX", name: "dYdX",
        rest_url: "https://dydx-rest.publicnode.com",      rest_url_env: "DYDX_REST_URL" },
      # publicnode does not serve Neutron.
      { key: "neutron",   prefix: "neutron",  denom: "untrn",  decimals: 6,  symbol: "NTRN", name: "Neutron",
        rest_url: "https://neutron-api.polkachu.com",      rest_url_env: "NEUTRON_REST_URL" },
      { key: "celestia",  prefix: "celestia", denom: "utia",   decimals: 6,  symbol: "TIA",  name: "Celestia",
        rest_url: "https://celestia-rest.publicnode.com",  rest_url_env: "CELESTIA_REST_URL" }
    ].freeze

    POLKADOT = "polkadot"

    # The P-Chain, where AVAX staking/delegation happens — not EVM-compatible,
    # so it shares nothing with the EVM C-Chain definitions above and needs
    # its own adapter/provider (Onchain::AvalanchePChainAdapter,
    # Provider::AvalanchePChain).
    AVALANCHE_P = "avalanche_p"

    SOLANA_STAKE = "solana_stake"

    POLYGON_STAKE = "polygon_stake"

    ETHEREUM_VALIDATOR = "ethereum_validator"

    # AVAX/token balances on Avalanche's actual EVM chain — not part of the
    # EVM array above because that array assumes every entry can share
    # Onchain::EvmAdapter's Blockscout-backed balance/token reads, and no
    # Blockscout instance exists for Avalanche C-Chain (see
    # Onchain::AvalancheCChainAdapter, which reads Avalanche's own public RPC
    # instead).
    AVALANCHE_C = "avalanche_c"

    BUILTIN = [
      Definition.new(
        key: BITCOIN,
        native: NativeAsset.new(symbol: "BTC", name: "Bitcoin", decimals: 8),
        token_kind: nil,
        adapter_class_name: "Onchain::BitcoinAdapter",
        adapter_options: {}
      ),
      *EVM.map do |evm|
        Definition.new(
          key: evm[:key],
          native: NativeAsset.new(symbol: evm[:symbol], name: evm[:name], decimals: 18),
          token_kind: "erc20",
          adapter_class_name: "Onchain::EvmAdapter",
          adapter_options: {
            chain: evm[:key],
            explorer_url: evm[:explorer_url],
            etherscan_chain_id: evm[:etherscan_chain_id],
            explorer_backend: evm[:explorer_backend]
          }.compact
        )
      end,
      Definition.new(
        key: SOLANA,
        native: NativeAsset.new(symbol: "SOL", name: "Solana", decimals: 9),
        token_kind: "spl",
        adapter_class_name: "Onchain::SolanaAdapter",
        adapter_options: {}
      ),
      *COSMOS_SDK.map do |cosmos|
        Definition.new(
          key: cosmos[:key],
          native: NativeAsset.new(symbol: cosmos[:symbol], name: cosmos[:name], decimals: cosmos[:decimals]),
          token_kind: nil,
          adapter_class_name: "Onchain::CosmosAdapter",
          adapter_options: cosmos.slice(:key, :prefix, :denom, :decimals, :rest_url, :rest_url_env).transform_keys(key: :chain)
        )
      end,
      Definition.new(
        key: POLKADOT,
        native: NativeAsset.new(symbol: "DOT", name: "Polkadot", decimals: 10),
        token_kind: nil,
        adapter_class_name: "Onchain::PolkadotAdapter",
        adapter_options: {}
      ),
      Definition.new(
        key: AVALANCHE_P,
        native: NativeAsset.new(symbol: "AVAX", name: "Avalanche", decimals: 9),
        token_kind: nil,
        adapter_class_name: "Onchain::AvalanchePChainAdapter",
        adapter_options: {}
      ),
      Definition.new(
        key: AVALANCHE_C,
        native: NativeAsset.new(symbol: "AVAX", name: "Avalanche", decimals: 18),
        token_kind: nil,
        adapter_class_name: "Onchain::AvalancheCChainAdapter",
        adapter_options: {}
      ),
      # A single Solana stake account, separate from the `solana` wallet
      # chain above - see Onchain::SolanaStakeAdapter for why a delegated
      # position can't be reached through the normal wallet balance read.
      Definition.new(
        key: SOLANA_STAKE,
        native: NativeAsset.new(symbol: "SOL", name: "Solana", decimals: 9),
        token_kind: nil,
        adapter_class_name: "Onchain::SolanaStakeAdapter",
        adapter_options: {},
        detectable: false
      ),
      # Native POL staked with Polygon validators, separate from the
      # `polygon` L2 wallet chain above - staking happens on Ethereum L1, see
      # Onchain::PolygonStakeAdapter.
      Definition.new(
        key: POLYGON_STAKE,
        native: NativeAsset.new(symbol: "POL", name: "Polygon", decimals: 18),
        token_kind: nil,
        adapter_class_name: "Onchain::PolygonStakeAdapter",
        adapter_options: {},
        detectable: false
      ),
      # A single Ethereum beacon-chain validator (native 32-ETH staking),
      # identified by its BLS pubkey rather than a wallet address - see
      # Onchain::EthereumValidatorAdapter. Liquid staking tokens (stETH,
      # rETH, etc.) need nothing new since they're already ordinary ERC-20s
      # the `ethereum` chain above picks up automatically.
      Definition.new(
        key: ETHEREUM_VALIDATOR,
        native: NativeAsset.new(symbol: "ETH", name: "Ethereum", decimals: 18),
        token_kind: nil,
        adapter_class_name: "Onchain::EthereumValidatorAdapter",
        adapter_options: {}
      )
    ].freeze

    class << self
      def all
        registry.values
      end

      def keys
        registry.keys
      end

      def find(key)
        registry[key.to_s]
      end

      def find!(key)
        find(key) || raise(UnknownChainError, "Unknown chain: #{key}")
      end

      def exists?(key)
        find(key).present?
      end

      def adapter_for(key, credentials: {})
        find!(key).adapter(credentials: credentials)
      end

      def valid_address?(key, address)
        definition = find(key)
        return false unless definition

        definition.adapter.valid_address?(address)
      end

      def contract_case_sensitive?(asset_kind)
        !CASE_INSENSITIVE_CONTRACT_KINDS.include?(asset_kind.to_s)
      end

      # The canonical spelling of an address on a chain, or the input stripped when
      # the chain is unknown.
      def canonical_address(key, address)
        definition = find(key)
        return address.to_s.strip unless definition

        definition.adapter.canonical_address(address)
      end

      # Chains whose address format accepts this string. A 0x address matches
      # every EVM network, which is what makes chain detection necessary.
      def matching(address)
        all.select { |definition| definition.adapter.valid_address?(address) }
      end

      # Test seam for the fake chain, and the hook a future plugin would use.
      def register(definition)
        unless definition.token_kind.nil? || INDEXED_TOKEN_KINDS.include?(definition.token_kind)
          raise Error, "token_kind #{definition.token_kind.inspect} has no unique index"
        end

        registry[definition.key.to_s] = definition
      end

      def unregister(key)
        registry.delete(key.to_s)
      end

      private
        def registry
          @registry ||= BUILTIN.index_by { |definition| definition.key.to_s }
        end
    end
  end
end
