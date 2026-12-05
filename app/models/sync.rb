class Sync < ApplicationRecord
  # We run a cron that marks any syncs that have not been resolved in 24 hours as "stale"
  # Syncs often become stale when new code is deployed and the worker restarts
  STALE_AFTER = 24.hours

  # The max time that a sync will show in the UI (after 5 minutes)
  VISIBLE_FOR = 5.minutes

  include AASM

  Error = Class.new(StandardError)

  belongs_to :syncable, polymorphic: true

  belongs_to :parent, class_name: "Sync", optional: true
  has_many :children, class_name: "Sync", foreign_key: :parent_id, dependent: :destroy

  scope :ordered, -> { order(created_at: :desc, id: :desc) }
  scope :incomplete, -> { where("syncs.status IN (?)", %w[pending syncing]) }
  # Cancel-requested syncs are excluded so spinners clear immediately and
  # sync_later stops piggybacking new requests onto a dying sync.
  scope :visible, -> { incomplete.where("syncs.created_at > ?", VISIBLE_FOR.ago).where(cancel_requested_at: nil) }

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
      incomplete.where("syncs.created_at < ?", STALE_AFTER.ago).find_each(&:mark_stale!)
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
        # may have widened it since the job loaded this sync, and one that
        # comes later sees the sync started (take_request).
        next unless start_with_current_window!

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

    # If this sync has a parent, try to finalize it so the child status propagates up the chain.
    parent&.finalize_if_all_children_finalized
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
    def log_status_change
      Rails.logger.info("changing from #{aasm.from_state} to #{aasm.to_state} (event: #{aasm.current_event})")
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
      syncable.broadcast_sync_complete
    rescue => e
      Rails.logger.error("Error performing post-sync for #{syncable_type} (#{syncable.id}): #{e.message}")
      report_error(e)
    ensure
      # A resync request outlives a post-sync failure.
      queue_full_resync
    end

    # A loan input can change while this sync runs. The running sync cannot
    # widen its own window, so run a fresh full sync now that this one is done.
    def queue_full_resync
      # A fresh read sees a request the web process wrote after this sync
      # loaded its own row.
      return unless Sync.where(id: id).pick(:full_resync_requested)

      # Another partial sync can already be running. Mark it instead of
      # reusing it through sync_later, which cannot widen a running window.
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
      queue_full_resync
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
