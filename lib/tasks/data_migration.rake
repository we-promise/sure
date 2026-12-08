namespace :data_migration do
  desc "Migrate duplicate securities"
  # 2025-05-22: older data allowed multiple rows with the same
  # ticker / exchange_operating_mic (case-insensitive, NULLs collapsed).
  # This task:
  #   1. Finds each duplicate group
  #   2. Chooses the earliest-created row as the keeper
  #   3. Merges the group into the keeper with Security::Merger, in one
  #      transaction: holdings (a colliding row keeps the more recently
  #      written one), trades, lots, prices, splits and tags move, the
  #      duplicates are deleted
  #   4. Syncs each affected account once, after the last group
  task migrate_duplicate_securities: :environment do
    puts "==> Scanning for duplicate securities…"

    duplicate_sets = Security
      .select("UPPER(ticker) AS up_ticker,
               COALESCE(UPPER(exchange_operating_mic), '') AS up_mic,
               COUNT(*) AS dup_count")
      .group("up_ticker, up_mic")
      .having("COUNT(*) > 1")
      .to_a

    puts "Found #{duplicate_sets.size} duplicate groups."
    account_ids = Set.new

    duplicate_sets.each_with_index do |set, idx|
      # Fetch duplicates ordered by creation; the first row becomes keeper
      duplicates_scope = Security
                           .where("UPPER(ticker) = ? AND COALESCE(UPPER(exchange_operating_mic), '') = ?",
                                  set.up_ticker, set.up_mic)
                           .order(:created_at)

      keeper = duplicates_scope.first
      next unless keeper

      duplicates = duplicates_scope.offset(1)

      dup_ids    = duplicates.ids

      # Skip if nothing to merge (defensive; shouldn't occur)
      next if dup_ids.empty?

      begin
        # The whole group in one transaction: it merges whole or not at all.
        counts = Security::Merger.merge_group!(duplicates.to_a, into: keeper, account_ids: account_ids)

        puts "[#{idx + 1}/#{duplicate_sets.size}] Merged #{dup_ids.join(', ')} → #{keeper.id} " \
             "(#{counts[:holdings_moved]} holdings moved, #{counts[:holdings_removed]} colliding holdings removed, " \
             "the more recently written row kept; #{counts[:trades]} trades, #{counts[:lots]} lots, " \
             "#{counts[:references]} references)"
      rescue => e
        puts "ERROR migrating #{dup_ids.join(', ')}: #{e.message}"
      end
    end

    puts "✅  Duplicate security migration complete."
  ensure
    # After the last group, so no sync runs against a half-merged set, and
    # also when the task stops partway, so committed groups are synced.
    Security::Merger.sync_accounts(account_ids)
  end

  desc "Migrate account valuation anchors"
  # 2025-07-10: Set opening_anchor kinds for valuations to support event-sourced ledger model.
  # Manual accounts get their oldest valuation marked as opening_anchor, which acts as the
  # starting balance for the account. Current anchors are only used for Plaid accounts.
  task migrate_account_valuation_anchors: :environment do
    puts "==> Migrating account valuation anchors..."

    manual_accounts = Account.manual.includes(valuations: :entry)
    total_accounts = manual_accounts.count
    accounts_processed = 0
    opening_anchors_set = 0

    manual_accounts.find_each do |account|
      accounts_processed += 1

      # Find oldest account entry
      oldest_entry = account.entries
                           .order("date ASC, created_at ASC")
                           .first

      # Check if it's a valuation that isn't already an anchor
      if oldest_entry && oldest_entry.valuation?
        derived_valuation_name = Valuation.build_opening_anchor_name(account.accountable_type)

        Account.transaction do
          oldest_entry.valuation.update!(kind: "opening_anchor")
          oldest_entry.update!(name: derived_valuation_name)
        end
        opening_anchors_set += 1
      end

      if accounts_processed % 100 == 0
        puts "[#{accounts_processed}/#{total_accounts}] Processed #{accounts_processed} accounts..."
      end
    rescue => e
      puts "ERROR processing account #{account.id}: #{e.message}"
    end

    puts "✅  Account valuation anchor migration complete."
    puts "    Processed: #{accounts_processed} accounts"
    puts "    Opening anchors set: #{opening_anchors_set}"
  end

  desc "Migrate balance components"
  # 2025-07-20: Migrate balance components to support event-sourced ledger model.
  # This task:
  #   1. Sets the flows_factor for each account based on the account's classification
  #   2. Sets the start_cash_balance, start_non_cash_balance, and start_balance for each balance
  #   3. Sets the cash_inflows, cash_outflows, non_cash_inflows, non_cash_outflows, net_market_flows, cash_adjustments, and non_cash_adjustments for each balance
  #   4. Sets the end_cash_balance, end_non_cash_balance, and end_balance for each balance
  task migrate_balance_components: :environment do
    puts "==> Migrating balance components..."

    BalanceComponentMigrator.run

    puts "✅  Balance component migration complete."
  end

  desc "Reconcile stored kinds of transfers into investment/crypto accounts"
  # 2026-10-08: older syncs and match paths left some legs of transfers into
  # investment/crypto accounts on a kind the current rules no longer give them
  # (see Transfer::InvestmentKindReconciler). Provider syncs only repair the
  # rows they replay. Idempotent; only transfer kinds are rewritten, standard
  # and one_time are left alone. Report totals for affected periods can change,
  # and reverting the code later does not restore the previous kinds.
  #
  #   DRY_RUN=1    print what would change without writing
  #   FAMILY_ID=id limit the run to one family
  task reconcile_investment_transfer_kinds: :environment do
    dry_run = ActiveModel::Type::Boolean.new.cast(ENV["DRY_RUN"]) || false
    scope = Transfer.all

    if ENV["FAMILY_ID"].present?
      family = Family.find_by(id: ENV["FAMILY_ID"])
      abort "No family with id #{ENV["FAMILY_ID"]}" unless family
      scope = scope.where(inflow_transaction_id: family.transactions.select(:id))
    end

    result = Transfer::InvestmentKindReconciler.new(scope: scope, dry_run: dry_run).run

    puts "#{dry_run ? "Dry run: " : ""}checked #{result.checked} transfers into investment/crypto accounts"
    if result.changed.empty?
      puts "No legs needed a new kind."
    else
      result.changed.each { |change, count| puts "  #{change}: #{count}" }
    end
  end

  desc "Clear the Investment Contributions category from plain transfer legs"
  # Clears the Investment Contributions category from legs whose kind is now a
  # plain transfer (funds_movement, cc_payment) but which still carry the
  # category of their old kind, as a sync, a match or
  # reconcile_investment_transfer_kinds can leave them, unless the user locked
  # the category. Idempotent.
  #
  # Run reconcile_investment_transfer_kinds first. A leg still stored as a
  # plain transfer whose transfer makes it a contribution can carry a
  # category the user picked in the transfer editor before the editor locked
  # its choice; the reconciler gives the leg back its contribution kind, which
  # takes it out of this task's scope.
  #
  #   DRY_RUN=1      print what would change without writing
  #   FAMILY_ID=id   limit the run to one family
  #   BATCH_SIZE=n   rows per batch (default 1,000)
  task clear_stale_contribution_categories: :environment do
    dry_run = ActiveModel::Type::Boolean.new.cast(ENV["DRY_RUN"]) || false
    batch_size = Integer(ENV.fetch("BATCH_SIZE", 1_000))
    abort "BATCH_SIZE must be positive" unless batch_size.positive?
    scope = Transaction.all

    if ENV["FAMILY_ID"].present?
      family = Family.find_by(id: ENV["FAMILY_ID"])
      abort "No family with id #{ENV["FAMILY_ID"]}" unless family
      scope = scope.where(id: family.transactions.select(:id))
    end

    stale = scope.with_stale_contribution_category
    # Bounded batches, read and written one at a time, so a large cleanup
    # neither loads every id nor holds every row's lock at once. Each batch's
    # rows are locked and rechecked as they are written, and only their
    # entries are touched (Transaction.reassign_category!).
    count = if dry_run
      stale.count
    else
      cleared = 0
      stale.in_batches(of: batch_size) do |batch|
        cleared += Transaction.drop_stale_contribution_categories!(Transaction.where(id: batch.select(:id)))
      end
      cleared
    end

    puts "#{dry_run ? "Dry run: " : ""}#{count} plain transfer legs #{dry_run ? "would lose" : "lost"} the Investment Contributions category"
  end
end
