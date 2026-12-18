# Running Solid Queue

Sure defaults to Sidekiq. Set `JOB_QUEUE_ADAPTER=solid_queue` on every Rails producer and worker to store Active Job work in the primary PostgreSQL database. Run the worker with `bin/jobs`. It starts the selected backend and handles termination signals. Keep Redis configured for the cache, rate limits, enqueue guards and shared AI state. Action Cable has its own `CABLE_ADAPTER` setting.

Both Compose examples pass the adapter to web and worker. For an older Compose file, add `JOB_QUEUE_ADAPTER: ${JOB_QUEUE_ADAPTER:-sidekiq}` and `JOB_SCHEDULES_PAUSED: ${JOB_SCHEDULES_PAUSED:-false}` to the shared Rails environment and set the worker command to `sh -c 'if [ -x bin/jobs ]; then exec bin/jobs; else exec bundle exec sidekiq; fi'`, as the examples do, so pinning an image released before `bin/jobs` still starts Sidekiq. Custom process managers should pass the same environment to every instance. Apply the normal Rails migrations before enabling the adapter. New databases can load the checked-in schema. On a fresh database the worker restarts a few times (`relation "solid_queue_recurring_tasks" does not exist`) until web has run the migrations, then settles.

Backups of the primary now include queue payloads and failures, so a restore rewinds the queue along with your data. Jobs that were queued or scheduled when the backup was taken run again after the restore, even if they finished in the meantime. Jobs that were running show as claimed until Solid Queue notices that the worker holding them is gone, which takes about five minutes. Then they become failed executions (`SolidQueue::Processes::ProcessPrunedError`) and are not retried. After a restore, check the failed jobs (see [Inspection](#inspection)) and retry or discard each one.

## Cutover and rollback

Switch during a maintenance window. Each backend owns its own pending work. Changing the adapter only affects subsequent enqueues, including follow-up jobs from running workers.

1. Deploy the new code and additive schema while the existing adapter is selected. Take recoverable backups of both PostgreSQL and Redis, including the keys/configuration needed to restore the installation. Preserve the old worker image and configuration.
2. Stop producers, including web traffic, webhook ingestion, scripts and any external schedulers. Restart **all** old workers on the **old adapter** with `JOB_SCHEDULES_PAUSED=true`. This disables recurring ticks while the dispatcher and workers continue processing delayed jobs, retries and follow-ups. Use graceful shutdown and allow long-running imports and syncs to finish.
3. For Sidekiq, inspect every queue, Busy, Scheduled, Retries and Dead in the existing dashboard. For Solid Queue, inspect ready, claimed, scheduled, blocked and failed executions. Wait for active and future work to drain and check again after the last job finishes. Reconcile dead or failed jobs and pending domain records individually, including imports awaiting a publish or revert and parent syncs awaiting children. If delayed work must run later, postpone the switch or keep a ledger with its identity, due time and observed effects for an explicit recovery. A zero ready count alone is insufficient.
4. Gracefully stop every old worker. Keep its storage intact. Start the target worker with schedules still paused and the new adapter configured everywhere. Check worker heartbeats, then verify one manual sync and one small import end to end before reopening writes. Enable recurring work on the target by removing the pause and restarting its workers. Confirm the two Settings schedules match their enable flags, weekday rules and local times. Check the last completed occurrence before replaying any tick missed around the switch.
5. To roll back, repeat steps 2–4 with Solid Queue as the old backend and Sidekiq as the target. Roll back on a release that includes Solid Queue: images released before it ignore `JOB_SCHEDULES_PAUSED`, so their recurring jobs would start before you check the schedules in step 4. A rollback after broken workers fail to drain requires reconciling the outstanding SQL jobs first. An import or provider operation may already have committed even if its job later failed. Retain both stores and the queue tables for inspection. Restoring an older application database would also rewind financial data.

## Inspection

A super admin can see recent worker heartbeats as a live worker count, plus ready, claimed, scheduled and failed counts in **Settings → Background jobs** and **System health → Jobs**. Force-cancellation is disabled under Solid Queue because aggregate queue state cannot establish the liveness of a particular domain record. The Sidekiq dashboard and its global health banner are specific to Sidekiq.

From a Rails console on the selected instance these read-only queries list active processes, work pending across all queues and recent failures. The failure summary omits arguments and exception messages, which may contain financial data.

```ruby
SolidQueue::Process.order(:kind).pluck(:kind, :name, :last_heartbeat_at)
SolidQueue::ReadyExecution.group(:queue_name).count
SolidQueue::ClaimedExecution.count
SolidQueue::ScheduledExecution.group(:queue_name).count
SolidQueue::BlockedExecution.group(:queue_name).count
SolidQueue::FailedExecution.includes(:job).order(id: :desc).limit(20).map do |failure|
  [failure.job_id, failure.job.active_job_id, failure.job.class_name, failure.exception_class, failure.created_at]
end
SolidQueue::RecurringTask.order(:key).pluck(:key, :schedule, :queue_name)
```

Settings shows how many jobs failed but not which ones, and it can't retry or discard them. Do that from the console, using a `job_id` from the failure summary above. Retrying runs the job again with its original arguments. Check first that the work it does hasn't already happened. For each failed job, run one of these:

```ruby
SolidQueue::Job.find(job_id).retry    # run it again
SolidQueue::Job.find(job_id).discard  # drop it
```

These act on **every** failed job at once. Run one or the other, and only after checking the whole list:

```ruby
SolidQueue::FailedExecution.retry_all(SolidQueue::Job.failed)
SolidQueue::FailedExecution.discard_all_in_batches
```

## Execution differences

- Solid Queue reads the same static job definitions from `config/schedule.yml`. Auto-sync and weekday market-data imports are dynamic tasks. Workers reconcile these at scheduler startup, and Settings changes reach live schedulers on their polling interval (five seconds by default). A tick already enqueued can still run. Solid Queue resumes with future ticks after a restart. Sidekiq's missed-tick grace setting applies only to Sidekiq.
- Job-specific Active Job retries and discards run first. Unhandled job errors use the existing Sidekiq retry policy, including opt-outs and the default 25 retries with increasing delay and jitter. Solid Queue represents retries as scheduled jobs and exhausted errors as failed executions. A worker process lost mid-job can leave a failed execution requiring operator inspection. Completed jobs are pruned after one day by the hourly cleanup task.
- Jobs declaring an until-executed lock use a Solid Queue semaphore per class and argument key. Most discard conflicting work. Questrade and SnapTrade activity fetches wait for the account lock because fetches can cover different date ranges. The semaphore expires after one day for crash recovery. Delayed jobs acquire the lock when dispatched. Domain-level publish claims, sync joining, database locks and Redis guards still apply.
- Solid Queue polls queues in configured order. General jobs and AI jobs have separate workers. AI lanes share one process for local model coordination, with interactive jobs polled first. That worker has twice `RAILS_AI_MAX_THREADS` threads. Chat and other interactive jobs run on at most half of them and the remaining AI lanes on the other half, like Sidekiq's two AI capsules, so a chat always has a thread, and so do the tool and import jobs a chat can wait on. Of the jobs waiting for a thread, imports and indexing go before background work, and a chat waiting its turn shows as waiting in line. The limit is applied where a job is enqueued, so set the same `RAILS_AI_MAX_THREADS` on web as on the AI worker. A general-only worker counts as `1`: with a higher value on the AI worker, AI work it enqueues can hold the non-chat lanes to one job at a time until they have been idle for an hour. A share lasts an hour: once an AI job has run, or waited for a worker, for longer than that, one more job from its half can start. That worker reports its local model host's line to the web, so a chat reply waiting there shows as waiting in line, as under Sidekiq. Weighted polling and historical dashboard counters differ. A worker with `RAILS_AI_MAX_THREADS=0` handles only general work. At least one AI worker is needed for chat and PDF imports.
- Plan PostgreSQL connections for the supervisor, dispatcher, scheduler and each worker process as well as the web tier. The default configuration uses one general execution thread and two AI threads. Queues and threading are configured in `config/queue.yml`. Validate effective configuration with `bin/jobs check` under `JOB_QUEUE_ADAPTER=solid_queue`.
