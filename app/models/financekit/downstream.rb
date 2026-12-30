class Financekit::Downstream
  ADVISORY_LOCK_SCOPE = "financekit_downstream".freeze

  # Takes a scope rather than loaded records and keeps only the ids. A pending
  # batch carries its payload — up to Financekit::MAX_BYTES, retained for seven
  # days — and an applied batch no longer counts against the inbox cap, so a
  # backlog awaiting downstream work has no ceiling of its own.
  def initialize(item, scope)
    @item = item
    @batch_ids = scope.where(downstream_completed_at: nil).pluck(:id)
  end

  def perform!
    return if @batch_ids.empty?

    # A drain covers a whole backlog, so diagnostics name the newest batch in it
    # and count the rest: that keeps a capture traceable from upload through
    # import to its downstream work without loading the payload bytes of every
    # batch to describe them. Plucked up front so the failure path below needs
    # no query of its own.
    @identity = FinancekitBatch.where(id: @batch_ids)
      .order(sequence: :desc, chunk_index: :desc).pick(:batch_id, :capture_id, :sequence)
    account_provider = nil

    with_publisher_claim do
      # Re-read inside the claim. Two workers can snapshot the same ids before
      # either runs — a per-upload job and the periodic sweep overlap this way —
      # and without this the second one repeats the whole family fan-out.
      pending = FinancekitBatch.where(id: @batch_ids, downstream_completed_at: nil).pluck(:id)
      next if pending.empty?

      # Scheduling and both completion writes in one transaction. Committing the
      # two writes separately left batches complete alongside stale publisher
      # health, which the recovery sweep then skipped because it only looks for
      # incomplete batches. Scheduling outside it was no better: a failed health
      # write rolled the batch back after the jobs were already queued, so
      # recovery ran the same rules again and recorded a second RuleRun per rule.
      # Enqueueing from inside is safe here because ApplicationJob sets
      # enqueue_after_transaction_commit, so SyncJob and ApplyRulesJob are deferred to
      # the commit and dropped outright if it rolls back.
      #
      # The fan-out itself costs the same whether one capture or fifty just
      # landed, so a drain pays for it once rather than once per capture.
      completed_at = Time.current
      changed_from = earliest_changed_dates(pending)
      FinancekitBatch.transaction do
        @item.selected_accounts.includes(financekit_account_lineage: [ :account, :account_provider ]).find_each do |mapping|
          account_provider = mapping.financekit_account_lineage.account_provider
          schedule_account_sync(mapping.account, changed_from[mapping.id] || Date.current) if mapping.account
        end
        # Only the per-account fan-out above belongs to one account provider.
        # Anything failing after it is the publisher's, so drop the attribution.
        account_provider = nil
        @item.family.auto_match_transfers!(on_or_after: changed_from.values.min || Date.current)
        ApplyRulesJob.perform_later(@item.family, warm_reports: true)

        FinancekitBatch.where(id: pending)
          .update_all(downstream_completed_at: completed_at, updated_at: completed_at)
        @item.update!(last_downstream_at: completed_at)
      end
      Financekit::Diagnostics.capture(item: @item, source: self.class.name,
        message: "FinanceKit downstream scheduling completed", event: "downstream_completed",
        **identity_details(pending.size))
    end
  rescue StandardError => error
    Financekit::Diagnostics.capture(item: @item, source: self.class.name, level: "error",
      message: "FinanceKit downstream scheduling failed", event: "downstream_failed",
      account_provider: account_provider, error_class: error.class.name,
      **identity_details(@batch_ids.size))
  end

  private
    # The earliest entry date these batches touched, by financekit account.
    # Matching from there on covers what the batches changed, as the import never
    # removes or changes a transfer's leg. An older pair that only becomes
    # matchable later, such as when an exchange rate arrives, is left to the next
    # family sync.
    def earliest_changed_dates(batch_ids)
      FinancekitTransaction
        .joins(:entry, financekit_account: { financekit_item: :financekit_batches })
        .where(financekit_batches: { id: batch_ids })
        .where("financekit_batches.generation = financekit_transactions.generation")
        .where("financekit_batches.sequence = financekit_transactions.sequence")
        .group("financekit_transactions.financekit_account_id")
        .minimum("entries.date")
    end

    # The date limits the sync's transfer matching only: a linked account's
    # balances are always rebuilt in full, and unlinking it asks for a full sync
    # (FinancekitItem#revoke!). A running sync whose window covers
    # the date would take the request without running again, though it may have
    # read the account before this import, so it is asked for a full resync.
    # Entry.sync_account_from does the same after the commit, where a failure
    # would no longer leave the batches for the recovery sweep.
    def schedule_account_sync(account, date)
      running = account.syncs.visible.where(status: "syncing").first
      account.sync_later(window_start_date: date) unless running&.request_full_resync_while_running
    end

    # Same metadata keys Financekit::Diagnostics derives from a single batch, so
    # downstream events stay searchable alongside the rest of the capture.
    def identity_details(batches)
      batch_id, capture_id, sequence = @identity
      { batches: batches, batch_id: batch_id, capture_id: capture_id, sequence: sequence }
    end

    def with_publisher_claim
      acquired = ActiveRecord::Base.connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?)", advisory_lock_key ])
      )
      # Another worker holds this publisher's downstream work. It completes the
      # batches it claimed, and the sweep picks up anything left behind.
      return unless acquired

      begin
        yield
      ensure
        ActiveRecord::Base.connection.execute(
          ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_unlock(?)", advisory_lock_key ])
        )
      end
    end

    def advisory_lock_key
      # Matches the keying used by the other advisory-locked jobs in this app.
      @advisory_lock_key ||= Digest::MD5.hexdigest("#{ADVISORY_LOCK_SCOPE}:#{@item.id}").to_i(16) % (2**62)
    end
end
