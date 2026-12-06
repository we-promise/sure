# frozen_string_literal: true

# Orchestrates all Binance sub-importers and upserts a single combined BinanceAccount.
class BinanceItem::Importer
  # Every sub-importer swallows its own error and answers with an empty asset
  # list, so "the wallet is empty" and "nothing could be fetched" arrive here
  # looking identical. Raising on the second keeps the sync honest instead of
  # reporting a successful import of nothing.
  class AllRequestsFailed < StandardError; end

  attr_reader :binance_item, :binance_provider

  def initialize(binance_item, binance_provider:)
    @binance_item = binance_item
    @binance_provider = binance_provider
  end

  def import
    Rails.logger.info "BinanceItem::Importer #{binance_item.id} - starting import"

    spot_result   = BinanceItem::SpotImporter.new(binance_item, provider: binance_provider).import
    margin_result = BinanceItem::MarginImporter.new(binance_item, provider: binance_provider).import
    earn_result   = BinanceItem::EarnImporter.new(binance_item, provider: binance_provider).import
    futures_result = BinanceItem::FuturesImporter.new(binance_item, provider: binance_provider).import
    funding_result = BinanceItem::FundingImporter.new(binance_item, provider: binance_provider).import

    results = [ spot_result, margin_result, earn_result, futures_result, funding_result ]
    all_assets = results.flat_map { |result| tagged_assets(result) }

    if nothing_answered?(results, funding_result)
      raise AllRequestsFailed, results.filter_map { |result| result[:error] }.uniq.join("; ")
    end

    # A source that failed tells us nothing about what it holds, and the
    # holdings processor removes anything missing from this list. Writing only
    # the sources that answered would therefore delete live positions on a
    # transient error or a permission-scoped key. Their last known assets are
    # carried instead: stale until the source answers again, which beats gone.
    all_assets = with_carried_over_assets(all_assets, results)

    # An emptied wallet still has to be written down. Returning here left the
    # previous payload in place, and the holdings processor reads that payload —
    # so assets already sold were re-imported as today's holdings on every sync
    # and never went away. Only skipped when there is nothing to correct yet.
    if all_assets.empty? && binance_item.binance_accounts.find_by(account_type: "combined").nil?
      return { success: true, assets_imported: 0, total_usd: 0 }
    end

    quotes = quote_assets(all_assets)
    total_usd = calculate_total_usd(all_assets, quotes)

    upsert_binance_account(
      all_assets: all_assets,
      total_usd: total_usd,
      quotes: quotes,
      spot_raw: spot_result[:raw],
      margin_raw: margin_result[:raw],
      earn_raw: earn_result[:raw],
      futures_raw: futures_result[:raw],
      funding_raw: funding_result[:raw]
    )

    binance_item.upsert_binance_snapshot!({
      "spot" => spot_result[:raw],
      "margin" => margin_result[:raw],
      "earn" => earn_result[:raw],
      "futures" => futures_result[:raw],
      "funding" => funding_result[:raw],
      "imported_at" => Time.current.iso8601
    })

    Rails.logger.info "BinanceItem::Importer #{binance_item.id} - imported #{all_assets.size} assets, total_usd=#{total_usd}"

    { success: true, assets_imported: all_assets.size, total_usd: total_usd }
  end

  private

    # On a new connection, an empty funding wallet as the only answer would
    # report a successful import of nothing: that wallet only holds money in
    # transit, so it is usually empty and does not show the wallet could be
    # read. On an existing account it is a real answer, written down like any
    # other, while the sources that failed keep their last known assets.
    def nothing_answered?(results, funding_result)
      answered = results.reject { |result| result[:error].present? }
      return true if answered.empty?

      answered == [ funding_result ] && funding_result[:assets].empty? &&
        binance_item.binance_accounts.find_by(account_type: "combined").nil?
    end

    def tagged_assets(result)
      result[:assets].map { |a| a.merge(source: result[:source]) }
    end

    # Every fresh balance stands, and a failed source's last known balances
    # are added back. A coin may have moved out of that source since, into a
    # wallet that answered: what a symbol gained in the answering wallets is
    # taken off its carried balances, so the coin is not counted twice.
    def with_carried_over_assets(fresh_assets, results)
      failed = results.select { |result| result[:error].present? }
      return fresh_assets if failed.empty?

      # A partial failure returns normally, so it never reaches the rescue in
      # BinanceItem#import_latest_binance_data. Without this the only trace is
      # an application log line, and support has nothing against the connection
      # saying part of the wallet went unread.
      record_partial_failure(failed)

      sources = failed.map { |result| result[:source] }
      previous = binance_item.binance_accounts.find_by(account_type: "combined")&.raw_payload&.dig("assets")
      return fresh_assets if previous.blank?

      carried, answered_before = previous.map(&:deep_symbolize_keys)
        .partition { |asset| sources.include?(asset[:source]) }
      carried = net_of_moves(carried, held_by_symbol(fresh_assets), held_by_symbol(answered_before))
      return fresh_assets if carried.empty?

      Rails.logger.warn(
        "BinanceItem::Importer #{binance_item.id} - carrying #{carried.size} asset(s) " \
        "from unavailable source(s): #{sources.join(', ')}"
      )

      fresh_assets + carried
    end

    # Debts are carried as they were: only what is held can have moved.
    def net_of_moves(carried, held_now, held_before)
      gained = Hash.new { |hash, symbol| hash[symbol] = [ held_now[symbol] - held_before[symbol], 0 ].max }

      carried.filter_map do |asset|
        total = asset[:total].to_d
        next asset unless total.positive?

        moved = [ gained[asset[:symbol]], total ].min
        next asset if moved.zero?

        gained[asset[:symbol]] -= moved
        scale_asset(asset, (total - moved) / total) if moved < total
      end
    end

    def held_by_symbol(assets)
      assets.each_with_object(Hash.new(0.to_d)) do |asset, held|
        total = asset[:total].to_d
        held[asset[:symbol]] += total if total.positive?
      end
    end

    # The earn importer reads free and locked back from this payload, so they
    # shrink with the total.
    def scale_asset(asset, ratio)
      %i[total free locked net].each_with_object(asset.dup) do |key, scaled|
        scaled[key] = (asset[key].to_d * ratio).to_s("F") if asset.key?(key)
      end
    end

    def record_partial_failure(failed)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Binance import read only part of the wallet",
        source: self.class.name,
        provider_key: "binance",
        family: binance_item.family,
        metadata: {
          binance_item_id: binance_item.id,
          unavailable_sources: failed.map { |result| result[:source] },
          errors: failed.to_h { |result| [ result[:source], result[:error] ] }
        }
      )
    end

    # The holdings processor values each holding with these same quotes, so the
    # account total and its holdings agree even when a quote had to be reused.
    def quote_assets(assets)
      previous = binance_item.binance_accounts.find_by(account_type: "combined")&.raw_payload&.dig("quotes")
      pricer = BinanceAccount::AssetPricer.new(binance_provider, previous_quotes: previous || {})

      assets.filter_map { |asset| asset[:symbol] if asset[:total].to_d.nonzero? }.uniq.each_with_object({}) do |symbol, quotes|
        quote = pricer.quote(symbol)
        quotes[symbol] = quote if quote
      rescue StandardError => e
        Rails.logger.warn "BinanceItem::Importer - could not get price for #{symbol}: #{e.message}"
      end
    end

    def calculate_total_usd(assets, quotes)
      assets.sum do |asset|
        quantity = asset[:total].to_d
        next 0 if quantity.zero?

        quantity * quotes.dig(asset[:symbol], "price_usd").to_d
      end.round(2)
    end

    def upsert_binance_account(all_assets:, total_usd:, quotes:, spot_raw:, margin_raw:, earn_raw:, futures_raw:, funding_raw:)
      ba = binance_item.binance_accounts.find_or_initialize_by(account_type: "combined")

      ba.assign_attributes(
        name: binance_item.institution_name.presence || "Binance",
        currency: "USD",
        current_balance: total_usd,
        institution_metadata: build_institution_metadata(all_assets),
        raw_payload: {
          "spot" => spot_raw,
          "margin" => margin_raw,
          "earn" => earn_raw,
          "futures" => futures_raw,
          "funding" => funding_raw,
          "assets" => all_assets.map(&:stringify_keys),
          "quotes" => quotes,
          "fetched_at" => Time.current.iso8601
        }
      )

      ba.save!
      ba
    end

    def build_institution_metadata(all_assets)
      %w[spot margin earn futures funding].each_with_object({}) do |source, hash|
        source_assets = all_assets.select { |a| a[:source] == source }
        hash[source] = {
          "asset_count" => source_assets.size,
          "assets" => source_assets.map { |a| a[:symbol] }
        }
      end
    end
end
