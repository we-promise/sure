class Sync < ApplicationRecord
  # We run a cron that marks any syncs that have not been resolved in 24 hours as "stale"
  # Syncs often become stale when new code is deployed and the worker restarts
  STALE_AFTER = 24.hours

  # The max time that a sync will show in the UI (after 5 minutes)
  VISIBLE_FOR = 5.minutes

  include AASM

  Error = Class.new(StandardError)

  # Raised when another process is already executing a sync for the same
  # syncable. SyncJob retries on it, so the sync stays pending and runs once
  # the other one has finished instead of interleaving with it.
  ConcurrentSyncError = Class.new(Error)

  belongs_to :syncable, polymorphic: true

  belongs_to :parent, class_name: "Sync", optional: true
  has_many :children, class_name: "Sync", foreign_key: :parent_id, dependent: :destroy

  scope :ordered, -> { order(created_at: :desc, id: :desc) }
  scope :incomplete, -> { where("syncs.status IN (?)", %w[pending syncing]) }
  # Cancel-requested syncs are excluded so spinners clear immediately and
  # sync_later stops piggybacking new requests onto a dying sync.
  scope :visible, -> { incomplete.where("syncs.created_at > ?", VISIBLE_FOR.ago).where(cancel_requested_at: nil) }
  # Syncs a new sync_later request can piggyback on: the visible ones, plus
  # older pending syncs whose SyncJob is still retrying. Such a sync is waiting
  # for a long-running sync of the same syncable to release its lock; without
  # this every later trigger would queue yet another full sync behind it.
  # SyncJob stamps last_attempted_at on every attempt, so a pending sync whose
  # job was lost stops attracting requests and the next trigger enqueues anew.
  # A waiter is no longer joined once the hourly SyncCleanerJob could mark it
  # stale before it runs: a request folded into it would be dropped with it.
  JOINABLE_ATTEMPT_WINDOW = 5.minutes
  JOINABLE_MAX_AGE = STALE_AFTER - 1.hour
  # Balances-only syncs (SimplefinItemsController#balances) are never joined:
  # sync_later requests a full sync, which such a sync would not run.
  scope :joinable, -> {
    visible.or(
      where(status: "pending", cancel_requested_at: nil)
        .where("syncs.last_attempted_at > ?", JOINABLE_ATTEMPT_WINDOW.ago)
        .where("syncs.created_at > ?", JOINABLE_MAX_AGE.ago)
    ).where("COALESCE((syncs.data ->> 'balances_only')::boolean, false) = false")
  }

  # Set on an account sync that left its announcement to its connection
  # (announced_by_connection?) until one path announces it.
  LEFT_ANNOUNCEMENT = "COALESCE((syncs.data ->> 'announced_by_connection')::boolean, false)"

  after_commit :update_family_sync_timestamp, on: [ :create, :update ]

  serialize :sync_stats, coder: JSON

  validate :window_valid

  # Sync state machine
  aasm column: :status, timestamps: true do
    state :pending, initial: true
    state :syncing
    state :completed
    state :failed
    state :stale

    after_all_transitions :handle_transition

    event :start, after_commit: :handle_start_transition do
      transitions from: :pending, to: :syncing
    end

    event :complete, after_commit: :handle_completion_transition do
      transitions from: :syncing, to: :completed
    end

    event :fail do
      transitions from: :syncing, to: :failed
    end

    # Marks a sync that never completed within the expected time window
    event :mark_stale, after_commit: :handle_stale_transition do
      transitions from: %i[pending syncing], to: :stale
    end
  end

  class << self
    def clean
      # A hung holder may not yet have been idle for HUNG_LOCK_IDLE_AFTER when
      # its sync went stale, so started syncs stay eligible for lock release on
      # later sweeps for a while, not only on the stale transition. A syncable
      # with a running sync is skipped: that sync holds the lock now.
      stale.where.not(syncing_at: nil)
        .where("syncs.created_at > ?", (STALE_AFTER + HUNG_LOCK_RETRY_FOR).ago)
        .where(<<~SQL.squish)
          NOT EXISTS (
            SELECT 1 FROM syncs running
            WHERE running.status = 'syncing'
              AND running.syncable_type = syncs.syncable_type AND running.syncable_id = syncs.syncable_id
          )
        SQL
        .select("DISTINCT ON (syncable_type, syncable_id) syncs.*")
        .order(:syncable_type, :syncable_id, created_at: :desc)
        .each(&:release_hung_execution_lock)

      incomplete.where("syncs.created_at < ?", STALE_AFTER.ago).find_each do |sync|
        was_syncing = sync.syncing?
        sync.mark_stale!
        sync.release_hung_execution_lock if was_syncing
      end

      # A connection waiting on a lost account job would announce the accounts
      # that did finish only once written off above, a day later. Announce them
      # once it has run longer than a sync shows in the UI.
      incomplete.where.not(syncable_type: %w[Family Account])
        .where("syncs.created_at < ?", VISIBLE_FOR.ago)
        .where(id: where(syncable_type: "Account").where(LEFT_ANNOUNCEMENT).select(:parent_id))
        .find_each(&:announce_left_accounts)
    end

    def for_family(family, resource_owner: nil)
      query = where(syncable_type: "Family", syncable_id: family.id)
      query = query.or(where(syncable_type: "Account", syncable_id: account_syncable_ids(family, resource_owner)))

      family_syncable_associations.each do |association|
        query = query.or(
          where(syncable_type: association.klass.name, syncable_id: family.public_send(association.name).select(:id))
        )
      end

      query
    end

    def for_syncables(syncables)
      syncables = Array(syncables).compact
      return none if syncables.empty?

      scope = none
      syncables.group_by { |record| record.class.base_class.name }.each do |type, records|
        ids = records.map(&:id)
        scope = scope.or(where(syncable_type: type, syncable_id: ids))
      end
      scope
    end

    def latest_by_syncable(syncables)
      keyed_syncables = syncable_keys(syncables)
      return {} if keyed_syncables.empty?

      latest = for_syncables(syncables)
        .select("DISTINCT ON (syncable_type, syncable_id) syncs.*")
        .order("syncable_type, syncable_id, created_at DESC, id DESC")
        .includes(:children)
        .index_by { |sync| [ sync.syncable_type, sync.syncable_id ] }

      keyed_syncables.index_with { |key| latest[key] }
    end

    def latest_completed_by_syncable(syncables)
      keyed_syncables = syncable_keys(syncables)
      return {} if keyed_syncables.empty?

      latest = for_syncables(syncables)
        .completed
        .select("DISTINCT ON (syncable_type, syncable_id) syncs.*")
        .order("syncable_type, syncable_id, created_at DESC, id DESC")
        .index_by { |sync| [ sync.syncable_type, sync.syncable_id ] }

      keyed_syncables.index_with { |key| latest[key] }
    end

    def syncing_by_syncable(syncables)
      keyed_syncables = syncable_keys(syncables)
      return {} if keyed_syncables.empty?

      syncing_keys = for_syncables(syncables)
        .visible
        .distinct
        .pluck(:syncable_type, :syncable_id)
        .to_set

      keyed_syncables.index_with { |key| syncing_keys.include?(key) }
    end

    # True iff the family has any pending/syncing Sync — across its own row,
    # its accounts, and every Syncable provider `*_items` association. Built
    # on `for_family` so new provider integrations are picked up automatically
    # via `family_syncable_associations` reflection (no hand-rolled list).
    def any_incomplete_for?(family)
      for_family(family).incomplete.exists?
    end

    private
      def syncable_keys(syncables)
        Array(syncables).compact.uniq { |record| [ record.class.base_class.name, record.id ] }
          .map { |record| [ record.class.base_class.name, record.id ] }
      end

      def account_syncable_ids(family, resource_owner)
        (resource_owner ? resource_owner.accessible_accounts : family.accounts)
          .where(family_id: family.id)
          .select(:id)
      end

      def family_syncable_associations
        Family.reflect_on_all_associations(:has_many).select do |association|
          association.name.to_s.end_with?("_items") &&
            association.klass.included_modules.include?(Syncable)
        rescue NameError
          false
        end
      end
  end

  def in_progress?
    pending? || syncing?
  end

  # Mirrors the `visible` scope for in-memory checks on preloaded syncs.
  def visible?
    in_progress? && created_at > VISIBLE_FOR.ago
  end

  def terminal?
    completed? || failed? || stale?
  end

  def api_error_payload
    return unless failed? || stale?
    return if stale? && error.blank?

    {
      message: stale? ? "Sync became stale before completion" : "Sync failed"
    }
  end

  def perform
    # Entry#scheduled?, Balance::SyncCache and Balance::ForwardCalculator all
    # key off Date.current -- without this, a job worker (no request, no
    # Localize#switch_timezone) runs them in the app's default zone (UTC),
    # not the family's, so a scheduled entry can materialize hours early or
    # late around midnight depending on the family's offset from UTC.
    Time.use_zone(family&.resolved_time_zone || Time.zone) do
      Rails.logger.tagged("Sync", id, syncable_type, syncable_id) do
        # This can happen on server restarts or if Sidekiq enqueues a duplicate job
        unless may_start?
          Rails.logger.warn("Sync #{id} is not in a valid state (#{aasm.from_state}) to start.  Skipping sync.")
          next
        end

        with_syncable_execution_lock do
          # Re-read under the lock: while this job waited, the sync may have been
          # run by a duplicate job, cancelled or marked stale, its window widened
          # by a joined request, and the syncable deleted.
          refresh_after_lock
          unless may_start?
            Rails.logger.warn("Sync #{id} is no longer startable (#{aasm.current_state}) after acquiring the lock. Skipping sync.")
            next
          end

          # Guard: syncable may have been deleted while job was queued
          unless syncable.present?
            Rails.logger.warn("Sync #{id} - syncable #{syncable_type}##{syncable_id} no longer exists. Marking as failed.")
            start! if may_start?
            fail! if may_fail?
            update(error: "Syncable record was deleted")
            next
          end

          # Guard: syncable may be scheduled for deletion
          if syncable.respond_to?(:scheduled_for_deletion?) && syncable.scheduled_for_deletion?
            Rails.logger.warn("Sync #{id} - syncable #{syncable_type}##{syncable_id} is scheduled for deletion. Skipping sync.")
            start! if may_start?
            fail! if may_fail?
            update(error: "Syncable record is scheduled for deletion")
            next
          end

          # Started under the row lock, with the window read again: a request
          # may have widened it, or a cancellation landed, since the check
          # above, and one that comes later sees the sync started (take_request).
          unless start_with_current_window!
            Rails.logger.warn("Sync #{id} was cancelled or resolved before it could start. Skipping sync.")
            next
          end

          begin
            syncable.perform_sync(self)
          rescue => e
            # Re-check state under a row lock (with_lock reloads): the sync may
            # have been terminalized externally (marked stale by SyncCleanerJob)
            # while this job was still running. An unguarded fail! on the in-memory
            # record would silently overwrite that terminal status.
            with_lock { fail! if may_fail? }
            update(error: e.message)
            report_error(e) unless e.try(:reported?)
          ensure
            finalize_if_all_children_finalized
          end
        end
      end
    end
  end

  # Requests cooperative cancellation of this sync tree. Only this sync
  # carries the flag: pending descendants are marked stale immediately (their
  # queued jobs no-op via the may_start? guard), while descendants whose jobs
  # are already running finish their work honestly — finalization then
  # resolves this sync to stale instead of completed. Returns false when the
  # sync is already terminal.
  def request_cancel!
    result = with_lock do
      if pending?
        # Job hasn't started — safe to resolve immediately; the queued job
        # will no-op via the may_start? guard.
        update!(cancel_requested_at: Time.current)
        mark_stale!
        :cancelled_before_start
      elsif syncing?
        update!(cancel_requested_at: Time.current)
        :cancel_requested
      end
    end
    return false if result.nil?

    # Both paths cascade: a pending sync resolved above went terminal without
    # its job ever running, so nothing else will ever call
    # finalize_if_all_children_finalized for it — without this, a parent
    # waiting on the cancelled child stays syncing until the 24h sweep.
    # finalize_if_all_children_finalized re-reads under lock!, so it safely
    # no-ops on this sync's own branch when already terminal.
    cancel_pending_descendants!
    finalize_if_all_children_finalized

    true
  end

  # Announces the accounts that finished and left their announcement to this
  # connection, as they would have themselves, with a single family toast for
  # all of them. Used when the connection will not announce them: it went stale
  # or its post-sync failed, or it is still waiting on a lost account job
  # (clean).
  def announce_left_accounts
    accounts = claim_left_announcements(children.where(syncable_type: "Account"))
      .includes(:syncable)
      .filter_map(&:syncable)
    return if accounts.empty?

    accounts.each(&:broadcast_refresh)
    family.broadcast_sync_complete
  rescue => e
    Rails.logger.error("Error announcing the accounts left to #{syncable_type} sync (#{syncable_id}): #{e.message}")
    report_error(e)
  end

  # Fresh DB read — cancellation is requested from the web process while this
  # sync's job holds a stale in-memory copy of the record.
  def cancel_requested?
    self.class.where(id: id).pick(:cancel_requested_at).present?
  end

  # Finalizes the current sync AND parent (if it exists)
  def finalize_if_all_children_finalized
    Sync.transaction do
      lock!

      # Eagerly load children once so that all_children_finalized? and
      # has_failed_children? can filter in-memory without additional DB queries.
      children.load

      # If this is the "parent" and there are still children running, don't finalize.
      return unless all_children_finalized?

      if syncing?
        if cancel_requested_at?
          # User asked for cancellation while work was in flight. Whatever
          # children completed keep their data; the tree resolves to stale
          # (which also skips post-sync below).
          mark_stale!
        elsif has_failed_children?
          fail!
        else
          complete!
        end
      end

      # If we make it here, the sync is finalized.  Run post-sync, regardless of failure/success —
      # unless the sync was terminalized externally (marked stale by SyncCleanerJob while its job
      # was still running). A stale sync's job has been written off: re-running transfer matching,
      # rules, and broadcasts for it would apply side effects for work the system already abandoned.
      perform_post_sync unless stale?
    end

    announce_if_connection_written_off

    # If this sync has a parent, try to finalize it so the child status propagates up the chain.
    parent&.finalize_if_all_children_finalized
  end

  # Takes a sync request for this sync. A pending sync widens its window. A
  # running sync cannot widen its window, so when the request reaches further
  # it is marked for a full sync once it finishes (queue_full_resync). Returns
  # false when it can take no request any more, so the caller starts a new
  # sync.
  #
  # The status is read again under the sync's row lock, as the in-memory copy
  # can be stale: the job starting a pending sync locks its row (perform), as
  # does a finalizer, which then takes the syncable's lock that the caller
  # holds. SKIP LOCKED treats a locked row as no longer taking requests
  # instead of waiting on it: a sync being started has read its window, and a
  # sync being finalized has done its work and may already have read its flag.
  def take_request(new_window_start_date, new_window_end_date)
    taken = Sync.transaction do
      current = Sync.where(id: id, status: %w[pending syncing]).lock("FOR UPDATE SKIP LOCKED").first
      next false unless current

      if current.pending?
        current.expand_window_if_needed(new_window_start_date, new_window_end_date)
        true
      else
        current.window_covers?(new_window_start_date, new_window_end_date) || current.update_columns(full_resync_requested: true)
      end
    end
    reload if taken
    taken
  end

  # If a sync is pending, we can adjust the window if new syncs are created with a wider window.
  def expand_window_if_needed(new_window_start_date, new_window_end_date)
    return unless pending?
    return if self.window_start_date.nil? && self.window_end_date.nil? # already as wide as possible

    earliest_start_date = if self.window_start_date && new_window_start_date
      [ self.window_start_date, new_window_start_date ].min
    else
      nil
    end

    latest_end_date = if self.window_end_date && new_window_end_date
      [ self.window_end_date, new_window_end_date ].max
    else
      nil
    end

    update(
      window_start_date: earliest_start_date,
      window_end_date: latest_end_date
    )
  end

  # The execution lock is session-level, so a job that hangs (rather than
  # crashes) keeps it after clean has written its sync off, and every later
  # sync of the syncable would wait forever. Ends the Postgres session holding
  # it once that session has been idle for HUNG_LOCK_IDLE_AFTER: a hung job is
  # not running queries. A sync that is actually working never sits idle that
  # long, so it is left alone. Should the hung job wake up, Active Record
  # reconnects and the job carries on without the lock; its stale status stays
  # and post-sync is skipped (see finalize_if_all_children_finalized), and
  # with_syncable_execution_lock reports the lost lock when it finishes.
  HUNG_LOCK_IDLE_AFTER = 1.hour
  HUNG_LOCK_RETRY_FOR = 1.day

  def release_hung_execution_lock
    key = syncable_execution_lock_key
    # Checks and signals in one statement, so a session that resumed after an
    # earlier lookup is not terminated.
    rows = self.class.connection.select_rows(self.class.sanitize_sql_array([ <<~SQL.squish, key >> 32, key & 0xFFFFFFFF, HUNG_LOCK_IDLE_AFTER.ago ]))
      SELECT l.pid, pg_terminate_backend(l.pid) FROM pg_locks l
      JOIN pg_stat_activity a ON a.pid = l.pid
      WHERE l.locktype = 'advisory' AND l.granted
        AND l.database = (SELECT oid FROM pg_database WHERE datname = current_database())
        AND l.classid = ? AND l.objid = ? AND l.objsubid = 1
        AND l.pid <> pg_backend_pid()
        AND a.state IN ('idle', 'idle in transaction', 'idle in transaction (aborted)')
        AND a.state_change < ?
    SQL

    rows.each do |pid, terminated|
      report_hung_lock_release(pid, terminated)
    end
  rescue ActiveRecord::StatementInvalid => e
    # e.g. the database role may not signal the worker's session
    report_hung_lock_release(nil, false, e)
  end

  # Marks this sync for a full sync once it finishes. Returns false when it
  # is finished or being finalized, so the caller queues a sync of its own:
  # a write that waited for the finalizer's lock would land on a finished
  # sync and be lost.
  def request_full_resync_while_running
    while_running { update_columns(full_resync_requested: true) }
  end

  protected
    def window_covers?(new_window_start_date, new_window_end_date)
      starts_inside = window_start_date.nil? || (new_window_start_date.present? && new_window_start_date >= window_start_date)
      ends_inside = window_end_date.nil? || (new_window_end_date.present? && new_window_end_date <= window_end_date)
      starts_inside && ends_inside
    end

    def cancel_pending_descendants!
      children.incomplete.find_each do |child|
        child.with_lock { child.mark_stale! if child.pending? }
        child.cancel_pending_descendants!
      end
    end

  private
    # Serializes sync execution per syncable. sync_later only dedupes against
    # syncs younger than VISIBLE_FOR, so a sync running longer than that lets a
    # second one be created and picked up by another worker; without this lock
    # both would run the materializers for the same records concurrently.
    #
    # Session-level (not xact) because perform does not run inside a
    # transaction. The lock is non-blocking, so nested syncs (a parent
    # finalizing from a child's job) can never deadlock, and it is re-entrant
    # on the same connection. It is released when the connection closes, so a
    # crashed worker cannot leave it held; a hung one is cut off by clean via
    # release_hung_execution_lock.
    def with_syncable_execution_lock
      connection = self.class.connection
      # uncached: jobs run with the query cache on, and a cached "false" from an
      # earlier attempt would keep the sync from ever acquiring the lock.
      acquired = self.class.uncached do
        connection.select_value(
          self.class.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?)", syncable_execution_lock_key ])
        )
      end

      unless acquired
        Rails.logger.info("Sync #{id} - another sync for #{syncable_type}##{syncable_id} is running. Deferring.")
        raise ConcurrentSyncError, "Another sync for #{syncable_type}##{syncable_id} is running"
      end

      begin
        yield
      ensure
        begin
          released = connection.execute(
            self.class.sanitize_sql_array([ "SELECT pg_advisory_unlock(?)", syncable_execution_lock_key ])
          ).getvalue(0, 0)
        rescue
          # The session may still hold the lock. Returned to the pool, the next
          # sync on it would re-enter the lock while every other worker waits,
          # so close the session (which releases the lock) instead.
          connection.throw_away!
          raise
        end

        # false: the session was replaced while the sync ran (ended by clean, or
        # dropped and reconnected by Active Record), so another sync of the
        # syncable may have run at the same time.
        report_lost_execution_lock unless ActiveModel::Type::Boolean.new.cast(released)
      end
    end

    # Only the status and window are read again; a full reload would also
    # drop the loaded syncable.
    def start_with_current_window!
      Sync.transaction do
        status, start_date, end_date = Sync.where(id: id).lock.pick(:status, :window_start_date, :window_end_date)
        next false unless status == "pending"

        self.window_start_date = start_date
        self.window_end_date = end_date
        clear_attribute_changes(%i[window_start_date window_end_date])
        start!
        true
      end
    end

    # reload drops the cached syncable; re-read it in place instead so the
    # instance the caller loaded stays the one that is synced. If it was
    # deleted, the association loads afresh and the guard sees nil.
    def refresh_after_lock
      loaded_syncable = association(:syncable).target
      reload
      return unless loaded_syncable

      begin
        association(:syncable).target = loaded_syncable.reload
      rescue ActiveRecord::RecordNotFound
        nil
      end
    end

    def report_hung_lock_release(pid, terminated, error = nil)
      message = if terminated
        "Ended hung session #{pid} holding the sync lock of #{syncable_type}##{syncable_id} for stale sync #{id}"
      else
        "Could not end the hung session holding the sync lock of #{syncable_type}##{syncable_id} for stale sync #{id}: " \
          "#{error&.message || "pg_terminate_backend returned false"}"
      end

      DebugLogEntry.capture(
        category: "sync",
        level: terminated ? "warn" : "error",
        message: message,
        source: self.class.name,
        family: syncable.is_a?(Family) ? syncable : syncable.try(:family),
        metadata: { sync_id: id, syncable_type: syncable_type, syncable_id: syncable_id, pid: pid }
      )
    end

    def report_lost_execution_lock
      DebugLogEntry.capture(
        category: "sync",
        level: "warn",
        message: "Sync #{id} no longer held the sync lock of #{syncable_type}##{syncable_id} when it finished; " \
          "another sync of it may have run at the same time",
        source: self.class.name,
        family: syncable.is_a?(Family) ? syncable : syncable.try(:family),
        metadata: { sync_id: id, syncable_type: syncable_type, syncable_id: syncable_id }
      )
    end

    def syncable_execution_lock_key
      # Same keying scheme as the other advisory-locked code paths in this app.
      Digest::MD5.hexdigest("sync:#{syncable_type}:#{syncable_id}").to_i(16) % (2**62)
    end

    def log_status_change
      Rails.logger.info("changing from #{aasm.from_state} to #{aasm.to_state} (event: #{aasm.current_event})")
    end

    # Runs the block while this sync's row is locked, if it is still syncing
    # and not locked by its finalizer; false otherwise.
    def while_running
      Sync.transaction do
        running = Sync.where(id: id, status: "syncing").lock("FOR UPDATE SKIP LOCKED").pick(:id)
        running.present? && yield
      end
    end

    def has_failed_children?
      children.any?(&:failed?)
    end

    def all_children_finalized?
      children.none? { |child| child.pending? || child.syncing? }
    end

    def perform_post_sync
      Rails.logger.info("Performing post-sync for #{syncable_type} (#{syncable.id})")
      syncable.perform_post_sync(self)
      if announced_by_connection?
        update_column(:data, (data || {}).merge("announced_by_connection" => true))
        @awaiting_connection_announcement = true
      else
        syncable.broadcast_sync_complete
      end
    rescue => e
      Rails.logger.error("Error performing post-sync for #{syncable_type} (#{syncable.id}): #{e.message}")
      report_error(e)
      # A connection whose post-sync failed announces nothing, so the accounts
      # that left their announcement to it would go unannounced.
      announce_left_accounts
    ensure
      # A resync request outlives a post-sync failure.
      queue_full_resync
    end

    # True for an account synced by its connection. The connection finalizes
    # right after its last account and announces with one family toast, which
    # reloads each open page (some connections also refresh each account page);
    # the account's own toast would reload them once more. Accounts of a family
    # sync announce themselves: the family can wait minutes for its slowest
    # connection. So do those of a connection that was cancelled or written
    # off, which announces nothing.
    # The connection can still be cancelled or written off after this returns
    # true: it then announces the accounts it was left (announce_left_accounts).
    def announced_by_connection?
      return false unless syncable_type == "Account" && parent_id

      Sync.where(id: parent_id, cancel_requested_at: nil)
        .where.not(syncable_type: "Family")
        .where.not(status: "stale")
        .exists?
    end

    # The flag above is committed with the account's finalization, so a
    # connection written off meanwhile could not see it (announce_left_accounts)
    # and no longer announces. Checked once that transaction has committed:
    # either the connection is still there and will announce, or it is not and
    # this account announces itself, unless announce_left_accounts claimed the
    # flag first.
    def announce_if_connection_written_off
      return unless @awaiting_connection_announcement

      @awaiting_connection_announcement = false
      return if announced_by_connection?

      syncable.broadcast_sync_complete if claim_left_announcements(Sync.where(id: id)).any?
    rescue => e
      Rails.logger.error("Error announcing #{syncable_type} (#{syncable_id}) after its connection was written off: #{e.message}")
      report_error(e)
    end

    # A loan input can change while this sync runs. The running sync cannot
    # widen its own window, so run a fresh full sync now that this one is done.
    def queue_full_resync
      # A fresh read sees a request the web process wrote after this sync
      # loaded its own row.
      return unless Sync.where(id: id).pick(:full_resync_requested)

      # Another partial sync can already be running. Mark it even when its
      # window covers the request; one being finalized is skipped (SKIP
      # LOCKED) and a new sync is queued.
      running = syncable.syncs.visible.where(status: "syncing").first
      syncable.sync_later unless running&.request_full_resync_while_running

      update_column(:full_resync_requested, false)
    rescue => e
      Rails.logger.error("Error queueing full resync for #{syncable_type} (#{syncable_id}): #{e.message}")
      report_error(e)
    end

    def report_error(error)
      Sentry.capture_exception(error) do |scope|
        scope.set_tags(sync_id: id)
      end
    end

    def report_warnings
      todays_sync_count = syncable.syncs.where(created_at: Date.current.all_day).count

      if todays_sync_count > 10
        Sentry.capture_exception(
          Error.new("#{syncable_type} (#{syncable.id}) has exceeded 10 syncs today (count: #{todays_sync_count})"),
          level: :warning
        )
      end
    end

    def handle_start_transition
      report_warnings
    end

    def handle_transition
      log_status_change
    end

    def handle_completion_transition
      family.touch(:latest_sync_completed_at)
    end

    # A stale sync skips post-sync, so a resync request must be processed here.
    def handle_stale_transition
      announce_left_accounts
      queue_full_resync
    end

    # Clears the flag of the syncs in scope that left their announcement to
    # their connection and returns those this call cleared. Every path that can
    # announce such an account (announce_left_accounts, from a stale or failed
    # connection or from clean, and announce_if_connection_written_off) claims
    # it first, so only one does.
    def claim_left_announcements(scope)
      ids = Sync.connection.select_values(<<~SQL.squish)
        UPDATE syncs SET data = data - 'announced_by_connection'
        WHERE syncs.id IN (#{scope.where(LEFT_ANNOUNCEMENT).select(:id).to_sql})
          AND #{LEFT_ANNOUNCEMENT}
        RETURNING syncs.id
      SQL
      Sync.where(id: ids)
    end

    def window_valid
      if window_start_date && window_end_date && window_start_date > window_end_date
        errors.add(:window_end_date, "must be greater than window_start_date")
      end
    end

    def update_family_sync_timestamp
      return if syncable.nil?
      return unless family&.persisted?

      family.touch(:latest_sync_activity_at)
    end

    def family
      return nil unless syncable

      if syncable.is_a?(Family)
        syncable
      else
        syncable.family
      end
    end
end
