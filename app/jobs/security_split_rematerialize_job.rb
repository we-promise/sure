# Rebuilds one account's holdings and balances for one security after a split
# row changes (Security::Split.record!, #revise!, #remove!, .move!). A split is
# a fact about the security, so every account holding it, in any family, gets a
# job.
#
# A sync already running may have read the splits before the change committed,
# and Syncable#sync_later would not widen its window (Sync#expand_window_if_needed
# only widens a pending sync). So while the account has a sync running, even one
# asked to cancel, the job waits for it, then materialises on its own. A pending
# sync has read nothing yet and doesn't hold the job back.
class SecuritySplitRematerializeJob < ApplicationJob
  SyncInProgress = Class.new(StandardError)

  # Once the attempts are spent the job starts again, later: a sync still
  # running would overwrite holdings rebuilt underneath it, and Sync.clean
  # marks one whose worker was lost stale, which ends the wait.
  retry_on SyncInProgress, wait: 30.seconds, attempts: 20 do |job, _error|
    job.class.set(wait: 5.minutes).perform_later(*job.arguments)
  end

  def perform(account, security)
    raise SyncInProgress if sync_running?(account)

    materialize(account, security)
  end

  private
    # In the account's own family zone: the write that enqueued this ran in
    # whichever family's zone recorded the split, and the holding calculators
    # end their walk on Date.current. An unknown zone keeps the current one,
    # as Localize#resolved_timezone does. A provider's reported balances go
    # back over the rebuilt ones, as they do after a sync.
    def materialize(account, security)
      zone = ActiveSupport::TimeZone[account.family.timezone.to_s] || Time.zone

      Time.use_zone(zone) do
        strategy = account.linked? ? :reverse : :forward
        Balance::Materializer.new(account, strategy: strategy, security_ids: [ security.id ]).materialize_balances
        Account::Syncer.new(account).apply_provider_balance_overrides
      end
    end

    # Any sync in progress, however old: one can run past Sync::VISIBLE_FOR,
    # and Sync.clean marks one whose worker was lost stale. A sync asked to
    # cancel still finishes its work (Sync#request_cancel!), so it is waited
    # for too.
    def sync_running?(account)
      account.syncs.where(status: "syncing").exists?
    end
end
