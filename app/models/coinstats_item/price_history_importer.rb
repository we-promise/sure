# frozen_string_literal: true

# Fetches past prices for the wallet coins of a connection that don't have them yet.
class CoinstatsItem::PriceHistoryImporter
  # Past this many, the problem is the connection or its credits rather than one coin.
  MAX_FAILURES = 3

  # @param coinstats_item [CoinstatsItem] Item containing the wallet accounts
  # @param coinstats_provider [Provider::Coinstats] API client instance
  def initialize(coinstats_item, coinstats_provider:)
    @coinstats_item = coinstats_item
    @coinstats_provider = coinstats_provider
  end

  # What can't be imported now is left for the next sync.
  def import
    failures = {}

    # The same coin is often held in several wallets. Coins are taken in no fixed order, so
    # ones that keep failing can't hold up the others for good.
    linked_accounts.group_by(&:account_id).to_a.shuffle.each do |coin_id, coinstats_accounts|
      break if failures.size >= MAX_FAILURES

      import_for(coin_id, coinstats_accounts)
    rescue => e
      failures[coin_id] = "#{e.class}: #{e.message}"
    end

    log_failures(failures) if failures.any?
  end

  private
    attr_reader :coinstats_item, :coinstats_provider

    def linked_accounts
      coinstats_item.coinstats_accounts.includes(:account).joins(:account).merge(Account.visible)
    end

    def import_for(coin_id, coinstats_accounts)
      price_histories = coinstats_accounts.map { |coinstats_account| CoinstatsAccount::PriceHistory.new(coinstats_account) }.select(&:needed?)
      return if price_histories.empty?

      chart = fetch_chart(coin_id)
      price_histories.each { |price_history| price_history.store(chart) }
    end

    def fetch_chart(coin_id)
      response = coinstats_provider.get_coin_chart(coin_id)
      raise response.error unless response.success? || no_chart?(response.error)

      response.data.to_a
    end

    def no_chart?(error)
      error.is_a?(Provider::Coinstats::Error) && error.details.to_h[:status_code].in?([ 400, 404 ])
    end

    def log_failures(failures)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "CoinStats price history could not be imported",
        source: self.class.name,
        provider_key: "coinstats",
        family: coinstats_item.family,
        metadata: { coinstats_item_id: coinstats_item.id, failures: failures }
      )
    end
end
