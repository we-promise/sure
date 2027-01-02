# frozen_string_literal: true

# Keyless EVM data source for zkSync Era, backed by the network's official block
# explorer API.
#
# Its Etherscan-compatible module answers the same actions as Routescan,
# including the token list, under /api. Two differences from Routescan: the list
# includes native ETH as a token at zkSync's system contract, and NFTs come back
# with no decimals, so both are dropped here. Self-hosters can point it
# elsewhere with ZKSYNC_EXPLORER_<CHAIN>_URL.
class Provider::ZksyncExplorer < Provider::Routescan
  URL_ENV_PREFIX = "ZKSYNC_EXPLORER"

  # zkSync's L2 base token contract; the native balance already reports it.
  NATIVE_TOKEN_CONTRACT = "0x000000000000000000000000000000000000800a"

  private
    def fungible_token?(token, contract)
      contract != NATIVE_TOKEN_CONTRACT && token["TokenDivisor"].to_s.present?
    end

    def api_url
      "/api"
    end
end
