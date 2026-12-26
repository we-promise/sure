module Syncable
  extend ActiveSupport::Concern

  included do
    has_many :syncs, as: :syncable, dependent: :destroy
    has_one :sync_schedule, as: :syncable, dependent: :destroy
  end

  def syncing?
    if Current.respond_to?(:syncing_by_syncable) && (syncing_by_syncable = Current.syncing_by_syncable)
      key = [ self.class.base_class.name, id ]
      return !!syncing_by_syncable[key] if syncing_by_syncable.key?(key)
    end

    if association(:syncs).loaded?
      syncs.any?(&:visible?)
    else
      syncs.visible.any?
    end
  end

  def latest_sync_record
    if Current.respond_to?(:latest_sync_by_syncable) && (latest_sync_by_syncable = Current.latest_sync_by_syncable)
      key = [ self.class.base_class.name, id ]
      return latest_sync_by_syncable[key] if latest_sync_by_syncable.key?(key)
    end

    if association(:syncs).loaded?
      syncs.max_by { |sync| [ sync.created_at, sync.id ] }
    else
      syncs.ordered.first
    end
  end

  def latest_completed_sync_record
    if Current.respond_to?(:latest_completed_sync_by_syncable) && (latest_completed_sync_by_syncable = Current.latest_completed_sync_by_syncable)
      key = [ self.class.base_class.name, id ]
      return latest_completed_sync_by_syncable[key] if latest_completed_sync_by_syncable.key?(key)
    end

    if association(:syncs).loaded?
      syncs.select(&:completed?).max_by { |sync| [ sync.created_at, sync.id ] }
    else
      syncs.completed.ordered.first
    end
  end

  # Schedules a sync for syncable.  If there is an existing sync pending/syncing for this syncable,
  # we do not create a new sync, and attempt to expand the sync window if needed. A running
  # sync cannot widen its window; a request reaching further marks it for a full sync
  # once it finishes (Sync#take_request).
  #
  # NOTE: Joins only `Sync.joinable` syncs, not every `incomplete` one, to prevent getting
  # stuck on stale syncs after server/Sidekiq restarts: syncs younger than 5 minutes, plus
  # pending syncs whose job is still retrying while another sync holds the lock. Any other
  # older sync is assumed lost, and a new sync is created.
  #
  # The job is enqueued after commit, so a queue that refuses it leaves the sync behind
  # with nothing to run it. It is failed before the error is raised, so that the next
  # request does not join it, and a parent whose syncer rescues the error neither waits
  # for it nor completes.
  def sync_later(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    created = nil
    Sync.transaction do
      with_lock do
        # A sync with the same parent (or none on both sides) is preferred, and
        # past the visible window it is the only one joined. Another parent
        # would finalize without waiting for it, and a standalone request joined
        # to a parent's sync, or adopted by one, would be lost if that parent
        # were cancelled; those get their own sync, which runs after the waiter.
        # Likewise a parent does not share a sync that another parent left behind
        # when it failed or was cancelled: it would complete without that account.
        joinable = self.syncs.joinable
        sync = joinable.where(parent_id: parent_sync&.id).ordered.first ||
          joinable.visible.ordered.detect { |other| parent_sync.nil? || other.parent.nil? || other.parent.in_progress? }

        sync = nil if sync && !sync.take_request(window_start_date, window_end_date)

        if sync
          Rails.logger.info("There is an existing recent sync, expanded its window if needed (#{sync.id})")

          # Update parent relationship if one is provided and sync doesn't already have a parent
          if parent_sync && !sync.parent_id
            sync.update!(parent: parent_sync)
          end
        else
          sync = created = self.syncs.create!(
            parent: parent_sync,
            window_start_date: window_start_date,
            window_end_date: window_end_date
          )

          SyncJob.perform_later(sync)
        end

        sync
      end
    end
  rescue
    created.fail_unqueued if created&.persisted?
    raise
  end

  def perform_sync(sync)
    syncer.perform_sync(sync)
  end

  # The finalized sync is passed for syncables whose post-sync work depends
  # on its window (Account); other syncers take no argument.
  def perform_post_sync(_sync = nil)
    syncer.perform_post_sync
  end

  def broadcast_sync_complete
    sync_broadcaster.broadcast
  end

  def sync_error
    own_sync_error || latest_sync_record&.children&.map(&:error)&.compact&.first
  end

  # The latest sync's own error, without those of the syncs it scheduled (an
  # item's per-account syncs).
  def own_sync_error
    latest_sync_record&.error
  end

  # An error from a sync the latest sync scheduled for one of these accounts.
  def sync_error_for(accounts)
    account_ids = accounts.map(&:id)
    latest_sync_record&.children&.filter_map { |child| child.error if account_ids.include?(child.syncable_id) }&.first
  end

  def last_synced_at
    latest_completed_sync_record&.completed_at
  end

  def last_sync_created_at
    latest_sync_record&.created_at
  end

  private
    def latest_sync
      latest_sync_record
    end

    def latest_completed_sync
      latest_completed_sync_record
    end

    def syncer
      self.class::Syncer.new(self)
    end

    def sync_broadcaster
      self.class::SyncCompleteEvent.new(self)
    end
end
