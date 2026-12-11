# frozen_string_literal: true

namespace :securities do
  # What a merge moved, and the rule it applied where holdings collided.
  merge_summary = lambda do |counts|
    "#{counts[:holdings_moved]} holdings moved, #{counts[:holdings_removed]} colliding holdings removed " \
      "(the more recently written row is kept), #{counts[:trades]} trades, #{counts[:lots]} lots, " \
      "#{counts[:references]} references"
  end

  # Rows that point at a security without being its own: lot origins and
  # provider securities of remapped holdings. A merge re-points them too.
  reference_count = lambda do |security_ids|
    HoldingLot.where(origin_security_id: security_ids).count + Holding.where(provider_security_id: security_ids).count
  end

  parse_dry_run_flag = lambda do |value, default:|
    case value.to_s.strip.downcase
    when "" then default
    when "0", "false", "no", "n" then false
    else true
    end
  end

  desc "De-duplicate securities based on ticker + exchange_operating_mic"
  task :deduplicate, [ :dry_run ] => :environment do |_t, args|
    dry_run = parse_dry_run_flag.call(args[:dry_run], default: false)
    account_ids = Set.new
    puts "Starting securities de-duplication... #{dry_run ? '(DRY RUN)' : ''}"

    # First handle securities without exchange_operating_mic
    securities_without_mic = Security.where(exchange_operating_mic: nil).where.not(ticker: nil)
    puts "\nFound #{securities_without_mic.count} securities without exchange_operating_mic"

    securities_without_mic.find_each do |security|
      # Find if there's a security with the same ticker that has an exchange_operating_mic
      canonical = Security.where.not(exchange_operating_mic: nil)
                        .where(ticker: security.ticker)
                        .order(created_at: :asc)
                        .first

      if canonical
        puts "\nProcessing #{security.ticker} (no MIC):"
        puts "  Canonical: #{canonical.id} (created: #{canonical.created_at}, MIC: #{canonical.exchange_operating_mic})"
        puts "  Duplicate without MIC: #{security.id}"

        # Count affected records
        holdings_count = Holding.where(security_id: security.id).count
        trades_count = Trade.where(security_id: security.id).count
        prices_count = Security::Price.where(security_id: security.id).count
        # A tag the canonical security already carries is not moved; the
        # duplicate's row goes with it.
        taggings_count = Tagging.where(taggable_type: "Security", taggable_id: security.id)
          .where.not(tag_id: Tagging.where(taggable_type: "Security", taggable_id: canonical.id).select(:tag_id))
          .count
        lots_count = HoldingLot.where(security_id: security.id).count
        references_count = reference_count.call(security.id)

        puts "  Would update:"
        puts "    - #{holdings_count} holdings"
        puts "    - #{trades_count} trades"
        puts "    - #{prices_count} prices"
        puts "    - #{taggings_count} taggings"
        puts "    - #{lots_count} lots"
        puts "    - #{references_count} references"

        unless dry_run
          begin
            # Moves everything that references the duplicate, lots and splits
            # included, and deletes it. The affected accounts sync at the end.
            counts = Security::Merger.merge_group!([ security ], into: canonical, account_ids: account_ids)
            puts "  ✓ Successfully merged and removed duplicate: #{merge_summary.call(counts)}"
          rescue => e
            puts "  ✗ Error processing #{security.ticker}: #{e.message}"
          end
        end
      end
    end

    # Now handle duplicates with same ticker + exchange_operating_mic
    duplicates = Security
      .where.not(ticker: nil)
      .where.not(exchange_operating_mic: nil)
      .group(:ticker, :exchange_operating_mic)
      .having("COUNT(*) > 1")
      .pluck(:ticker, :exchange_operating_mic)

    puts "\nFound #{duplicates.length} sets of duplicate securities with same ticker + MIC"
    total_holdings = 0
    total_trades = 0
    total_prices = 0
    total_taggings = 0
    total_lots = 0
    total_references = 0

    duplicates.each do |ticker, exchange_operating_mic|
      securities = Security.where(ticker: ticker, exchange_operating_mic: exchange_operating_mic)
        .order(created_at: :asc)

      canonical = securities.first
      group_duplicates = securities[1..]

      puts "\nProcessing #{ticker} (#{exchange_operating_mic}):"
      puts "  Canonical: #{canonical.id} (created: #{canonical.created_at})"
      puts "  Duplicates: #{group_duplicates.map(&:id).join(', ')}"

      # Count affected records
      holdings_count = Holding.where(security_id: group_duplicates).count
      trades_count = Trade.where(security_id: group_duplicates).count
      prices_count = Security::Price.where(security_id: group_duplicates).count
      # Each tag moves once (the first duplicate carries it over), and not at
      # all when the canonical security already has it.
      taggings_count = Tagging.where(taggable_type: "Security", taggable_id: group_duplicates.map(&:id))
        .where.not(tag_id: Tagging.where(taggable_type: "Security", taggable_id: canonical.id).select(:tag_id))
        .distinct.count(:tag_id)
      lots_count = HoldingLot.where(security_id: group_duplicates).count
      references_count = reference_count.call(group_duplicates.map(&:id))

      total_holdings += holdings_count
      total_trades += trades_count
      total_prices += prices_count
      total_taggings += taggings_count
      total_lots += lots_count
      total_references += references_count

      puts "  Would update:"
      puts "    - #{holdings_count} holdings"
      puts "    - #{trades_count} trades"
      puts "    - #{prices_count} prices"
      puts "    - #{taggings_count} taggings"
      puts "    - #{lots_count} lots"
      puts "    - #{references_count} references"

      unless dry_run
        begin
          # The whole group in one transaction: it merges whole or not at all.
          counts = Security::Merger.merge_group!(group_duplicates, into: canonical, account_ids: account_ids)
          puts "  ✓ Successfully merged and removed duplicates: #{merge_summary.call(counts)}"
        rescue => e
          puts "  ✗ Error processing #{ticker}: #{e.message}"
        end
      end
    end

    puts "\nSummary:"
    puts "  Total duplicate sets: #{duplicates.length}"
    puts "  Total affected records:"
    puts "    - #{total_holdings} holdings"
    puts "    - #{total_trades} trades"
    puts "    - #{total_prices} prices"
    puts "    - #{total_taggings} taggings"
    puts "    - #{total_lots} lots"
    puts "    - #{total_references} references"
    puts "  Mode: #{dry_run ? 'Dry run (no changes made)' : 'Live run (changes applied)'}"
    puts "\nDe-duplication complete!"
  ensure
    # After the last merge, so no sync runs against a half-merged set, and
    # also when the task stops partway, so committed merges are synced.
    Security::Merger.sync_accounts(account_ids)
  end

  desc "Relabel Warsaw (XWAR/WAR) security_prices wrongly stored as USD to PLN. Args: dry_run (default true)"
  task :backfill_warsaw_price_currency, [ :dry_run ] => :environment do |_t, args|
    raw_dry = args[:dry_run].presence || ENV["DRY_RUN"].presence
    dry_run = parse_dry_run_flag.call(raw_dry, default: true)

    puts "Warsaw price currency backfill (dry_run: #{dry_run})..."
    result = Security::WarsawPriceCurrencyBackfill.new(dry_run: dry_run, sync_accounts: !dry_run).call
    puts result.to_h.to_json
  end
end
