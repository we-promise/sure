class LunchflowItem::Importer
  include LunchflowTransactionHash

  attr_reader :lunchflow_item, :lunchflow_provider, :sync_start_date

  # sync_start_date: an explicit window start (the sync's), which overrides
  # where each account's fetch would otherwise start.
  def initialize(lunchflow_item, lunchflow_provider:, sync_start_date: nil)
    @lunchflow_item = lunchflow_item
    @lunchflow_provider = lunchflow_provider
    @sync_start_date = sync_start_date
  end

  def import
    Rails.logger.info "LunchflowItem::Importer - Starting import for item #{lunchflow_item.id}"

    # Step 1: Fetch all accounts from Lunchflow
    accounts_data = fetch_accounts_data
    unless accounts_data
      Rails.logger.error "LunchflowItem::Importer - Failed to fetch accounts data for item #{lunchflow_item.id}"
      return {
        success: false,
        error: "Failed to fetch accounts data",
        accounts_updated: 0,
        accounts_created: 0,
        accounts_failed: 0,
        accounts_pruned: 0,
        transactions_imported: 0,
        transactions_failed: 0,
        balances_failed: 0
      }
    end

    # Store raw payload
    begin
      lunchflow_item.upsert_lunchflow_snapshot!(accounts_data)
    rescue => e
      Rails.logger.error "LunchflowItem::Importer - Failed to store accounts snapshot: #{e.message}"
      # Continue with import even if snapshot storage fails
    end

    # Step 2: Update linked accounts and create records for new accounts from API
    accounts_updated = 0
    accounts_created = 0
    accounts_failed = 0
    accounts_pruned = 0

    if accounts_data[:accounts].present?
      # Get linked lunchflow account IDs (ones actually imported/used by the user)
      linked_account_ids = lunchflow_item.lunchflow_accounts
                                         .joins(:account_provider)
                                         .pluck(:account_id)
                                         .map(&:to_s)

      # Get all existing lunchflow account IDs (linked or not)
      all_existing_ids = lunchflow_item.lunchflow_accounts.pluck(:account_id).map(&:to_s)

      accounts_data[:accounts].each do |account_data|
        account_id = account_data[:id]&.to_s
        next unless account_id.present?
        next if account_data[:name].blank?

        if linked_account_ids.include?(account_id)
          # Update existing linked accounts
          begin
            import_account(account_data)
            accounts_updated += 1
          rescue => e
            accounts_failed += 1
            Rails.logger.error "LunchflowItem::Importer - Failed to update account #{account_id}: #{e.message}"
          end
        elsif !all_existing_ids.include?(account_id)
          # Create new unlinked lunchflow_account records for accounts we haven't seen before
          # This allows users to link them later via "Setup new accounts"
          begin
            lunchflow_account = lunchflow_item.lunchflow_accounts.build(
              account_id: account_id,
              name: account_data[:name],
              currency: account_data[:currency] || "USD"
            )
            lunchflow_account.upsert_lunchflow_snapshot!(account_data)
            accounts_created += 1
            Rails.logger.info "LunchflowItem::Importer - Created new unlinked account record for #{account_id}"
          rescue => e
            accounts_failed += 1
            Rails.logger.error "LunchflowItem::Importer - Failed to create account #{account_id}: #{e.message}"
          end
        end
      end

      # Remove records for accounts that no longer exist upstream so they don't
      # linger as unlinked "Need setup" accounts (#1861). Guarded to a non-empty
      # upstream list so a transient empty/failed response can't wipe out all
      # accounts.
      upstream_account_ids = accounts_data[:accounts].filter_map { |a| a[:id].to_s.presence }
      accounts_pruned = prune_orphaned_lunchflow_accounts(upstream_account_ids)
    end

    Rails.logger.info "LunchflowItem::Importer - Updated #{accounts_updated} accounts, created #{accounts_created} new (#{accounts_failed} failed), pruned #{accounts_pruned}"

    transactions_imported = 0
    transactions_failed = 0
    balances_failed = 0

    lunchflow_item.lunchflow_accounts.joins(:account).includes(:account_provider).merge(Account.visible).each do |lunchflow_account|
      begin
        result = fetch_and_store_transactions(lunchflow_account)
        if result[:success]
          transactions_imported += result[:transactions_count]
        else
          transactions_failed += 1
        end
      rescue => e
        transactions_failed += 1
        Rails.logger.error "LunchflowItem::Importer - Failed to fetch/store transactions for account #{lunchflow_account.account_id}: #{e.message}"
        # Continue with other accounts even if one fails
      end

      balances_failed += 1 unless fetch_and_update_balance(lunchflow_account)
    end

    Rails.logger.info "LunchflowItem::Importer - Completed import for item #{lunchflow_item.id}: #{accounts_updated} accounts updated, #{accounts_created} new accounts discovered, #{transactions_imported} transactions, #{balances_failed} balance failures"

    {
      success: accounts_failed == 0 && transactions_failed == 0 && balances_failed == 0,
      accounts_updated: accounts_updated,
      accounts_created: accounts_created,
      accounts_failed: accounts_failed,
      accounts_pruned: accounts_pruned,
      transactions_imported: transactions_imported,
      transactions_failed: transactions_failed,
      balances_failed: balances_failed
    }
  end

  private

    # Removes LunchflowAccount records that no longer exist upstream and are not
    # linked to any Account, so accounts deleted in Lunch Flow stop lingering as
    # unlinked records that pin the item to "Need setup" (#1861). Mirrors
    # SimpleFin's prune_orphaned_simplefin_accounts. LunchFlow linkage is only
    # via AccountProvider (no legacy FK), so a present account_provider means keep.
    #
    # account_id is nullable on lunchflow_accounts. A NULL account_id can never
    # match an upstream id, and `where.not(account_id: upstream_account_ids)`
    # alone would silently drop those rows (SQL `NULL NOT IN (...)` is never
    # TRUE). We explicitly OR them back in so a NULL-id unlinked record — which
    # has no upstream identity and would otherwise pin the item to "Need setup"
    # forever — is also pruned. The per-record account_provider guard below still
    # protects any linked record regardless of its account_id.
    def prune_orphaned_lunchflow_accounts(upstream_account_ids)
      return 0 if upstream_account_ids.blank?

      scope = lunchflow_item.lunchflow_accounts.includes(:account_provider)
      orphaned = scope
        .where.not(account_id: upstream_account_ids)
        .or(scope.where(account_id: nil))

      pruned = 0
      orphaned.each do |lunchflow_account|
        if lunchflow_account.account_provider.present?
          Rails.logger.info "LunchflowItem::Importer - Keeping stale LunchflowAccount id=#{lunchflow_account.id} account_id=#{lunchflow_account.account_id} (still linked to Account)"
          next
        end

        begin
          Rails.logger.info "LunchflowItem::Importer - Pruning orphaned LunchflowAccount id=#{lunchflow_account.id} account_id=#{lunchflow_account.account_id} (no longer exists upstream)"
          if lunchflow_account.destroy
            pruned += 1
          else
            # A before_destroy callback halted deletion — don't inflate the count.
            Rails.logger.warn "LunchflowItem::Importer - Destroy halted for LunchflowAccount id=#{lunchflow_account.id}; not counting as pruned"
          end
        rescue => e
          # Don't let one failed destroy abort the whole import (transactions are
          # fetched in a later step). Mirrors the importer's continue-on-error style.
          Rails.logger.error "LunchflowItem::Importer - Failed to prune LunchflowAccount id=#{lunchflow_account.id}: #{e.message}"
        end
      end

      pruned
    end

    def fetch_accounts_data
      begin
        accounts_data = lunchflow_provider.get_accounts
      rescue Provider::Lunchflow::LunchflowError => e
        # Handle authentication errors by marking item as requiring update
        if e.error_type == :unauthorized || e.error_type == :access_forbidden
          begin
            lunchflow_item.update!(status: :requires_update)
          rescue => update_error
            Rails.logger.error "LunchflowItem::Importer - Failed to update item status: #{update_error.message}"
          end
          # Fail the sync instead of completing it with nothing imported
          raise
        end
        Rails.logger.error "LunchflowItem::Importer - Lunch flow API error: #{e.message}"
        return nil
      rescue JSON::ParserError => e
        Rails.logger.error "LunchflowItem::Importer - Failed to parse Lunch flow API response: #{e.message}"
        return nil
      rescue => e
        Rails.logger.error "LunchflowItem::Importer - Unexpected error fetching accounts: #{e.class} - #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
        return nil
      end

      # Validate response structure
      unless accounts_data.is_a?(Hash)
        Rails.logger.error "LunchflowItem::Importer - Invalid accounts_data format: expected Hash, got #{accounts_data.class}"
        return nil
      end

      # Handle errors if present in response
      if accounts_data[:error].present?
        handle_error(accounts_data[:error])
        return nil
      end

      accounts_data
    end

    def import_account(account_data)
      # Validate account data structure
      unless account_data.is_a?(Hash)
        Rails.logger.error "LunchflowItem::Importer - Invalid account_data format: expected Hash, got #{account_data.class}"
        raise ArgumentError, "Invalid account data format"
      end

      account_id = account_data[:id]

      # Validate required account_id
      if account_id.blank?
        Rails.logger.warn "LunchflowItem::Importer - Skipping account with missing ID"
        raise ArgumentError, "Account ID is required"
      end

      # Only find existing accounts, don't create new ones during sync
      lunchflow_account = lunchflow_item.lunchflow_accounts.find_by(
        account_id: account_id.to_s
      )

      # Skip if account wasn't previously selected
      unless lunchflow_account
        Rails.logger.debug "LunchflowItem::Importer - Skipping unselected account #{account_id}"
        return
      end

      begin
        lunchflow_account.upsert_lunchflow_snapshot!(account_data)
        lunchflow_account.save!
      rescue ActiveRecord::RecordInvalid => e
        Rails.logger.error "LunchflowItem::Importer - Failed to save lunchflow_account: #{e.message}"
        raise StandardError.new("Failed to save account: #{e.message}")
      end
    end

    def fetch_and_store_transactions(lunchflow_account)
      fetches_history = history_needed?(lunchflow_account)
      start_date = determine_sync_start_date(lunchflow_account)
      # A window that starts after the last fetch leaves the days between them
      # unfetched, so the next fetch still resumes from the last one.
      synced_through = lunchflow_account.transactions_synced_through
      leaves_gap = sync_start_date.present? && synced_through.present? && start_date > synced_through.to_date
      fetch_started_at = Time.current
      include_pending = Rails.configuration.x.lunchflow.include_pending

      Rails.logger.info "LunchflowItem::Importer - Fetching transactions for account #{lunchflow_account.account_id} from #{start_date || "the beginning"} (include_pending=#{include_pending})"

      begin
        # Fetch transactions
        transactions_data = lunchflow_provider.get_account_transactions(
          lunchflow_account.account_id,
          start_date: start_date,
          include_pending: include_pending
        )

        # Optional: Debug logging
        if Rails.configuration.x.lunchflow.debug_raw
          Rails.logger.debug "Lunchflow raw response: #{transactions_data.to_json}"
        end

        # Validate response structure
        unless transactions_data.is_a?(Hash) && transactions_data[:transactions].is_a?(Array)
          Rails.logger.error "LunchflowItem::Importer - Invalid transactions_data format for account #{lunchflow_account.account_id}"
          return { success: false, transactions_count: 0, error: "Invalid response format" }
        end

        transactions_count = transactions_data[:transactions]&.count || 0
        Rails.logger.info "LunchflowItem::Importer - Fetched #{transactions_count} transactions for account #{lunchflow_account.account_id}"

        # Store transactions in the account.
        #
        # Transactions are keyed by their Lunchflow ID, or by a content hash when
        # Lunchflow returns a blank ID (as it does for some pending transactions).
        # Stored transactions were previously treated as immutable, so a
        # transaction that Lunchflow later flipped from pending to posted was
        # skipped as a duplicate and its stale pending snapshot was kept forever —
        # leaving the entry stuck with a "Pending" badge (#2735). We now refresh
        # the stored snapshot in place when the upstream payload changes, while
        # still deduplicating by key to prevent unbounded growth.
        if transactions_data[:transactions].present? || !include_pending
          begin
            existing_transactions = lunchflow_account.raw_transactions_payload.to_a

            # Stable key for a transaction: its real ID, or a content hash for the
            # blank IDs Lunchflow returns for some pending transactions.
            transaction_key = lambda do |tx|
              tx_with_access = tx.with_indifferent_access
              tx_with_access[:id].presence || content_hash_for_transaction(tx_with_access)
            end

            # Pool the existing snapshot into one bucket per key. Two genuinely
            # distinct purchases can share a content hash (Lunchflow returns blank IDs
            # for some pending transactions), so match incoming rows to stored rows
            # one-for-one rather than collapsing every same-key row into a single
            # entry. Collapsing regressed identical same-response purchases, dropping
            # one before LunchflowEntry::Processor could suffix the collision.
            existing_pool = Hash.new { |pool, key| pool[key] = [] }
            existing_transactions.each do |tx|
              next unless tx.is_a?(Hash)

              existing_pool[transaction_key.call(tx)] << tx
            end

            new_count = 0
            updated_count = 0
            merged = []

            pending_or_hold = lambda do |tx|
              next false unless tx.is_a?(Hash)
              tx_ia = tx.with_indifferent_access
              ActiveModel::Type::Boolean.new.cast(tx_ia[:isPending]) || LunchflowEntry::Processor.unidentified_hold?(tx_ia)
            end

            incoming_transactions = transactions_data[:transactions] || []
            if include_pending
              # Tag unidentified card holds as isPending: true
              incoming_transactions = incoming_transactions.map do |tx|
                next tx unless tx.is_a?(Hash)
                if LunchflowEntry::Processor.unidentified_hold?(tx) && !ActiveModel::Type::Boolean.new.cast(tx.with_indifferent_access[:isPending])
                  tx.merge("isPending" => true)
                else
                  tx
                end
              end
            else
              # If include_pending is disabled, filter out pending transactions and unidentified holds
              incoming_transactions = incoming_transactions.reject(&pending_or_hold)
            end

            incoming_transactions.each do |tx|
              next unless tx.is_a?(Hash)

              stored = existing_pool[transaction_key.call(tx)].shift
              if stored.nil?
                # New to the snapshot. A second same-response row that collides with
                # the first on content hash lands here too, so both are preserved.
                merged << tx
                new_count += 1
              elsif stored.with_indifferent_access == tx.with_indifferent_access
                # Unchanged since last sync; keep the stored copy as-is.
                merged << stored
              else
                # Upstream data changed (e.g. pending → posted); refresh the stored
                # snapshot so the status transition propagates to the processor.
                merged << tx
                updated_count += 1
              end
            end

            # Keep the stored rows the current response no longer returned, except a pending
            # one from the days it covers. That one has booked, maybe under a new id, or was
            # canceled; processing it again would add it as a second transaction.
            leftover = existing_pool.values.flatten(1).reject do |tx|
              pending_or_hold.call(tx) && (!include_pending || fetched_day?(tx, start_date))
            end
            merged_snapshot = merged + leftover

            if new_count > 0 || updated_count > 0 || merged_snapshot.size != existing_transactions.size
              Rails.logger.info "LunchflowItem::Importer - Storing #{new_count} new and #{updated_count} updated transactions (#{existing_transactions.count} existing) for account #{lunchflow_account.account_id}"
              lunchflow_account.upsert_lunchflow_transactions_snapshot!(merged_snapshot)
            else
              Rails.logger.info "LunchflowItem::Importer - No new or updated transactions to store (all #{incoming_transactions.count} unchanged) for account #{lunchflow_account.account_id}"
            end
          rescue => e
            Rails.logger.error "LunchflowItem::Importer - Failed to store transactions for account #{lunchflow_account.account_id}: #{e.message}"
            return { success: false, transactions_count: 0, error: "Failed to store transactions: #{e.message}" }
          end
        else
          Rails.logger.info "LunchflowItem::Importer - No transactions to store for account #{lunchflow_account.account_id}"
        end

        # Fetch holdings for investment/crypto accounts
        begin
          fetch_and_store_holdings(lunchflow_account)
        rescue => e
          # Log but don't fail sync if holdings fetch fails
          Rails.logger.warn "LunchflowItem::Importer - Failed to fetch holdings for account #{lunchflow_account.account_id}: #{e.message}"
        end

        sync_markers = {}
        sync_markers[:transactions_synced_through] = fetch_started_at unless leaves_gap
        sync_markers[:history_synced_from] = start_date if fetches_history
        lunchflow_account.update!(sync_markers)

        { success: true, transactions_count: transactions_count }
      rescue Provider::Lunchflow::LunchflowError => e
        Rails.logger.error "LunchflowItem::Importer - Lunchflow API error for account #{lunchflow_account.id}: #{e.message}"
        { success: false, transactions_count: 0, error: e.message }
      rescue JSON::ParserError => e
        Rails.logger.error "LunchflowItem::Importer - Failed to parse transaction response for account #{lunchflow_account.id}: #{e.message}"
        { success: false, transactions_count: 0, error: "Failed to parse response" }
      rescue => e
        Rails.logger.error "LunchflowItem::Importer - Unexpected error fetching transactions for account #{lunchflow_account.id}: #{e.class} - #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
        { success: false, transactions_count: 0, error: "Unexpected error: #{e.message}" }
      end
    end

    # A start date of nil fetches the full history.
    def fetched_day?(transaction, start_date)
      day = transaction.with_indifferent_access[:date].to_s.to_date
      day.present? && (start_date.nil? || day >= start_date)
    rescue Date::Error
      false
    end

    def fetch_and_update_balance(lunchflow_account)
      balance_data = lunchflow_provider.get_account_balance(lunchflow_account.account_id)

      return balance_failure(lunchflow_account, "Invalid balance response format") unless balance_data.is_a?(Hash)

      balance_info = balance_data[:balance]
      return balance_failure(lunchflow_account, "No balance data returned") if balance_info.blank?
      return balance_failure(lunchflow_account, "Invalid balance data format") unless balance_info.is_a?(Hash)
      return balance_failure(lunchflow_account, "No amount in balance data") if balance_info[:amount].blank?

      amount = BigDecimal(balance_info[:amount].to_s, exception: false)
      return balance_failure(lunchflow_account, "Invalid balance amount") unless amount&.finite?

      lunchflow_account.update!(
        current_balance: amount,
        currency: balance_info[:currency].presence || lunchflow_account.currency
      )
      true
    rescue => e
      balance_failure(lunchflow_account, "Balance fetch failed", error: e)
    end

    def balance_failure(lunchflow_account, reason, error: nil)
      message = "#{reason} for account #{lunchflow_account.account_id}; keeping previous Sure account balance"
      metadata = { account_id: lunchflow_account.account_id }
      if error
        metadata[:error_class] = error.class.name
        metadata[:error] = error.message
        metadata[:error_type] = error.error_type if error.respond_to?(:error_type)
      end

      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: message,
        source: self.class.name,
        provider_key: "lunchflow",
        family: lunchflow_item.family,
        account_provider: lunchflow_account.account_provider,
        metadata: metadata
      )
      Rails.logger.warn "LunchflowItem::Importer - #{message}#{": #{error.message}" if error}"
      false
    rescue => e
      Rails.logger.error "LunchflowItem::Importer - Failed to capture balance diagnostic: #{e.class} - #{e.message}"
      false
    end

    def fetch_and_store_holdings(lunchflow_account)
      # Only fetch holdings for investment/crypto accounts
      account = lunchflow_account.current_account
      return unless account.present?
      return unless [ "Investment", "Crypto" ].include?(account.accountable_type)

      # Skip if holdings are not supported for this account
      unless lunchflow_account.holdings_supported?
        Rails.logger.debug "LunchflowItem::Importer - Skipping holdings fetch for account #{lunchflow_account.account_id} (holdings not supported)"
        return
      end

      Rails.logger.info "LunchflowItem::Importer - Fetching holdings for account #{lunchflow_account.account_id}"

      begin
        holdings_data = lunchflow_provider.get_account_holdings(lunchflow_account.account_id)

        # Validate response structure
        unless holdings_data.is_a?(Hash)
          Rails.logger.error "LunchflowItem::Importer - Invalid holdings_data format for account #{lunchflow_account.account_id}"
          return
        end

        # Check if holdings are not supported (501 response)
        if holdings_data[:holdings_not_supported]
          Rails.logger.info "LunchflowItem::Importer - Holdings not supported for account #{lunchflow_account.account_id}, disabling future requests"
          lunchflow_account.update!(holdings_supported: false)
          return
        end

        # Store holdings payload for processing
        holdings_array = holdings_data[:holdings] || []
        Rails.logger.info "LunchflowItem::Importer - Fetched #{holdings_array.count} holdings for account #{lunchflow_account.account_id}"

        lunchflow_account.update!(raw_holdings_payload: holdings_array)
      rescue Provider::Lunchflow::LunchflowError => e
        Rails.logger.error "LunchflowItem::Importer - Lunchflow API error fetching holdings for account #{lunchflow_account.id}: #{e.message}"
        # Don't fail if holdings fetch fails
      rescue ActiveRecord::RecordInvalid => e
        Rails.logger.error "LunchflowItem::Importer - Failed to save holdings for account #{lunchflow_account.id}: #{e.message}"
        # Don't fail if holdings save fails
      rescue => e
        Rails.logger.error "LunchflowItem::Importer - Unexpected error fetching holdings for account #{lunchflow_account.id}: #{e.class} - #{e.message}"
        # Don't fail if holdings fetch fails
      end
    end

    # Starts from an explicit sync window when given. Otherwise starts from the
    # chosen start date (nil fetches the full history) when the
    # account needs history it doesn't have yet. Otherwise resumes from the last
    # successful fetch, so one that keeps failing doesn't leave a gap once the
    # item sync completes, but never goes back before the chosen start date.
    def determine_sync_start_date(lunchflow_account)
      return sync_start_date.to_date if sync_start_date.present?

      chosen_start = chosen_start_date
      return chosen_start if history_needed?(lunchflow_account)

      [ (lunchflow_account.transactions_synced_through - 7.days).to_date, chosen_start ].compact.max
    end

    # The chosen start date as a day on the family's calendar. The panel saves it
    # in the family's timezone, but syncs run in the app's zone.
    def chosen_start_date
      start = lunchflow_item.sync_start_date
      start && lunchflow_item.family.local_date(start)
    end

    # True until the account has a successful fetch on record, and again when the
    # chosen start date moves before the history already fetched or is cleared.
    # A blank history_synced_from means the account already has everything.
    def history_needed?(lunchflow_account)
      return true if lunchflow_account.raw_transactions_payload.to_a.empty? || lunchflow_account.transactions_synced_through.nil?

      synced_from = lunchflow_account.history_synced_from
      chosen_start = chosen_start_date
      synced_from.present? && (chosen_start.nil? || chosen_start < synced_from.to_date)
    end

    def handle_error(error_message)
      # Mark item as requiring update for authentication-related errors
      error_msg_lower = error_message.to_s.downcase
      needs_update = error_msg_lower.include?("authentication") ||
                     error_msg_lower.include?("unauthorized") ||
                     error_msg_lower.include?("api key")

      if needs_update
        begin
          lunchflow_item.update!(status: :requires_update)
        rescue => e
          Rails.logger.error "LunchflowItem::Importer - Failed to update item status: #{e.message}"
        end
      end

      Rails.logger.error "LunchflowItem::Importer - API error: #{error_message}"
      raise Provider::Lunchflow::LunchflowError.new(
        "Lunchflow API error: #{error_message}",
        :api_error
      )
    end
end
