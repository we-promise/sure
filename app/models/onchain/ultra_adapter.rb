# frozen_string_literal: true

# Ultra (UOS), an Antelope chain where a wallet is an account name rather than a
# key. The balance is the liquid UOS plus what the account staked for power and
# what is waiting to be refunded from an unstake; UOS spent on RAM is gone from
# the balance, as it is from the wallet. Transfers come from a public Hyperion
# indexer. Moves to and from the staking account are not transfers: the stake
# stays in the balance, so they would read as UOS that left and came back.
class Onchain::UltraAdapter
  include Onchain::ChainAdapter

  TOKEN_CONTRACT = "eosio.token"
  STAKE_ACCOUNT = "eosio.stake"
  DEFAULT_NODE_URL = "https://api.mainnet.ultra.io"
  # Indexes the chain from its first block; other public Hyperion instances
  # start later and would cut old accounts' history short.
  DEFAULT_HISTORY_URL = "https://ultra.eosusa.io"

  # An Antelope account name: up to 12 of a-z, 1-5 and dots, not ending with a
  # dot. Ultra issues no 13-character names.
  ACCOUNT_PATTERN = /\A[a-z1-5.]{0,11}[a-z1-5]\z/

  def initialize(credentials: {})
    @credentials = credentials
  end

  def valid_address?(address)
    ACCOUNT_PATTERN.match?(canonical_address(address))
  end

  # Names are lowercase on chain; a phone keyboard's capital is not another account.
  def canonical_address(address)
    address.to_s.strip.downcase
  end

  def fetch_snapshot(address)
    raise Onchain::Chains::Error, "Invalid Ultra account name" unless valid_address?(address)

    name = canonical_address(address)

    wrap_provider_errors do
      quantity = balance_of(name)
      movements = best_effort_movements { movements_for(name) }

      Onchain::Snapshot.new(
        assets: [ definition.native_asset(quantity: quantity, usd_price: usd_price) ],
        movements: movements || [],
        history_truncated: movements.nil? || provider.truncated
      )
    rescue Provider::Antelope::AccountNotFoundError
      raise Onchain::Chains::Error, "Ultra account not found"
    rescue Provider::Antelope::InvalidAddressError
      raise Onchain::Chains::Error, "Invalid Ultra account name"
    end
  end

  def provider_error_classes
    [ Provider::Antelope::RateLimitError, Provider::Antelope::Error ]
  end

  private
    attr_reader :credentials

    def definition
      Onchain::Chains.find!(Onchain::Chains::ULTRA)
    end

    def symbol
      definition.native.symbol
    end

    def provider
      @provider ||= Provider::Antelope.new(
        node_url: ENV["ULTRA_API_URL"].presence || DEFAULT_NODE_URL,
        history_url: ENV["ULTRA_HYPERION_URL"].presence || DEFAULT_HISTORY_URL,
        max_pages: Onchain::HistoryBudget.pages
      )
    end

    # Reads that fall on both sides of a stake or unstake would count the same
    # UOS twice or not at all, and the staked rows come in pages read one after
    # the other. The chain API cannot pin reads to a block, so a change is
    # detected instead: the staked rows are read twice, with the account read
    # before, between and after, and a balance is accepted only when the three
    # account reads agree and so do both passes over the rows. Otherwise it is
    # read again, up to BALANCE_READS times.
    BALANCE_READS = 3

    def balance_of(name)
      BALANCE_READS.times do
        account = provider.account(name)
        rows = provider.delegated_bandwidth(name)
        next unless balance_parts(provider.account(name)) == balance_parts(account)
        next unless provider.delegated_bandwidth(name) == rows
        next unless balance_parts(provider.account(name)) == balance_parts(account)

        return liquid_of(account) + rows.sum { |row| amount_of(row["power_weight"]) } + refund_of(account)
      end

      raise Provider::Antelope::ApiError, "Ultra account changed while its balance was read"
    end

    def balance_parts(account)
      [ account["core_liquid_balance"], account.dig("refund_request", "power_amount") ]
    end

    # The node leaves core_liquid_balance out for an account that never held UOS.
    def liquid_of(account)
      account["core_liquid_balance"].nil? ? 0.to_d : amount_of(account["core_liquid_balance"])
    end

    def refund_of(account)
      account["refund_request"].nil? ? 0.to_d : amount_of(account.dig("refund_request", "power_amount"))
    end

    def movements_for(name)
      provider.transfers(name, contract: TOKEN_CONTRACT).filter_map { |action| movement_from(action, name) }.uniq(&:external_id)
    end

    def movement_from(action, name)
      act = action.is_a?(Hash) ? action["act"] : nil
      return nil unless act.is_a?(Hash) && act["account"] == TOKEN_CONTRACT && act["name"] == "transfer"

      data = act["data"]
      return nil unless data.is_a?(Hash) && data["quantity"].to_s.end_with?(" #{symbol}")

      from = data["from"]
      to = data["to"]
      return nil if from == to || [ from, to ].include?(STAKE_ACCOUNT)

      amount = amount_of(data["quantity"])
      signed = if to == name
        amount
      elsif from == name
        -amount
      end
      return nil if signed.nil? || signed.zero?

      Onchain::Movement.new(
        external_id: "#{action["trx_id"]}-#{action["global_sequence"]}",
        symbol: symbol,
        contract: nil,
        amount: signed,
        timestamp: timestamp_of(action)
      )
    end

    # Hyperion stamps actions in UTC without saying so.
    def timestamp_of(action)
      value = action["@timestamp"] || action["timestamp"]
      raise Provider::Antelope::ApiError, "Hyperion returned an action without a time" if value.blank?

      ActiveSupport::TimeZone["UTC"].parse(value.to_s) || raise(Provider::Antelope::ApiError, "Hyperion returned a malformed time")
    rescue ArgumentError
      raise Provider::Antelope::ApiError, "Hyperion returned a malformed time"
    end

    # An Antelope asset string, "2572.47370000 UOS". A missing or foreign amount
    # must fail the sync, not read as zero.
    def amount_of(asset)
      match = /\A(\d+(?:\.\d+)?) #{Regexp.escape(symbol)}\z/.match(asset.to_s)
      raise Provider::Antelope::ApiError, "Ultra node returned a malformed amount" if match.nil?

      match[1].to_d
    end

    # The market data provider does not list UOS, so the snapshot carries the
    # price itself. Missing it costs the valuation, not the balance.
    def usd_price
      Provider::DefiLlama.new.current_usd_price(definition.native_price_id)
    rescue Provider::DefiLlama::Error => e
      Rails.logger.warn("Onchain::UltraAdapter - price unavailable: #{e.class}")
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Could not read the UOS price: #{e.class}",
        source: self.class.name,
        provider_key: "onchain_wallet",
        metadata: { chain: Onchain::Chains::ULTRA, price_id: definition.native_price_id, error: e.message }
      )
      nil
    end
end
