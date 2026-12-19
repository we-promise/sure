require "test_helper"

class SolidQueueTest < ActiveSupport::TestCase
  setup do
    Rails.application.reload_routes_unless_loaded
    @adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :solid_queue
    Sure.stubs(:solid_queue?).returns(true)
    ApplicationJob.stubs(:concurrency_limit).returns(1)
  end

  teardown do
    ActiveJob::Base.queue_adapter = @adapter
  end

  test "two manual sync requests share one queued sync" do
    account = accounts(:depository)
    sync = account.sync_later

    assert_equal sync, account.sync_later
    job = SolidQueue::Job.where(class_name: "SyncJob").sole
    assert job.ready?
    perform_next("high_priority")
    assert_predicate sync.reload, :completed?
  end

  test "only messages in ready assistant jobs are reported as queued" do
    response = messages(:chat1_assistant_response)
    AssistantResponseJob.perform_later(messages(:chat1_user), response)

    assert SolidQueueHealth.reply_queued?(response)
    refute SolidQueueHealth.reply_queued?(messages(:chat2_user))

    SolidQueue::ReadyExecution.claim([ BackgroundJobHealth::CHAT_QUEUE ], 1, nil).sole

    refute SolidQueueHealth.reply_queued?(response)
  end

  test "chats take at most their share of the AI threads, and one waiting its turn stays in line" do
    first = messages(:chat1_assistant_response)
    second = chats(:two).messages.create!(type: "AssistantMessage", content: "", ai_model: "gpt-4.1", status: :pending)
    AssistantResponseJob.perform_later(messages(:chat1_user), first)
    AssistantResponseJob.perform_later(messages(:chat1_user), second)

    assert_equal 1, SolidQueue::ReadyExecution.where(queue_name: BackgroundJobHealth::CHAT_QUEUE).count
    assert_equal 1, SolidQueue::BlockedExecution.count
    SolidQueue::ReadyExecution.claim([ BackgroundJobHealth::CHAT_QUEUE ], 1, nil).sole

    assert_not SolidQueueHealth.reply_queued?(first)
    assert SolidQueueHealth.reply_queued?(second)
  end

  test "imports and other AI work take at most their share of the AI threads, leaving chat one" do
    2.times { ProcessPdfJob.perform_later(imports(:pdf)) }
    AssistantResponseJob.perform_later(messages(:chat1_user), messages(:chat1_assistant_response))

    assert_equal 1, SolidQueue::ReadyExecution.where(queue_name: Ai::Routes.queue_for(:extract_pdf)).count
    assert_equal 1, SolidQueue::BlockedExecution.count
    assert SolidQueue::ReadyExecution.exists?(queue_name: BackgroundJobHealth::CHAT_QUEUE)
  end

  test "an import waiting for its share of the AI threads goes ahead of background work" do
    ProcessPdfJob.any_instance.stubs(:perform)
    ProcessPdfJob.perform_later(imports(:pdf))
    background = EnhanceProviderMerchantsJob.perform_later(families(:dylan_family))
    import = ProcessPdfJob.perform_later(imports(:pdf_processed))

    perform_next(Ai::Routes.queue_for(:extract_pdf))

    assert SolidQueue::Job.find_by!(active_job_id: import.job_id).ready?
    assert SolidQueue::Job.find_by!(active_job_id: background.job_id).blocked?
  end

  test "no job on an AI queue trades its share of the AI threads for a lock of its own" do
    Rails.application.eager_load!
    own_lock = ApplicationJob.descendants.reject { _1.concurrency_key.equal?(ApplicationJob.concurrency_key) }

    assert_not_empty own_lock
    assert_empty own_lock.select { _1.queue_name.is_a?(Proc) || Ai::Routes.ai_queues.include?(_1.queue_name) }.map(&:name)
  end

  test "publishing an import delivers the claimed work once" do
    import = imports(:transaction)
    import.update!(account: accounts(:depository), raw_file_str: "date,name,amount\n2024-01-01,Queue test,12\n",
      date_col_label: "date", name_col_label: "name", amount_col_label: "amount",
      date_format: "%Y-%m-%d", amount_type_strategy: "signed_amount")
    import.generate_rows_from_csv

    import.publish_later
    assert_raises(Import::AlreadyClaimedError) { import.publish_later }
    perform_next("high_priority")

    assert_predicate import.reload, :complete?
    assert_equal 1, import.account.entries.where(import: import).count
  end

  test "the enabled auto-sync schedule queues family syncs" do
    Setting.stubs(:auto_sync_enabled?).returns(true)
    AutoSyncScheduler.sync!
    task = SolidQueue::RecurringTask.dynamic.find_by!(key: AutoSyncScheduler::JOB_NAME)
    task.enqueue(at: Time.current)

    assert_difference -> { families(:dylan_family).syncs.count }, 1 do
      perform_next("scheduled")
    end
    assert SolidQueue::Job.where(class_name: "SyncJob", queue_name: "high_priority").exists?
  end

  test "market data schedule changes replace a live task and preserve its arguments" do
    Setting.stubs(:market_data_sync_enabled?).returns(true)
    Setting.stubs(:market_data_sync_timezone).returns("America/New_York")
    Setting.stubs(:market_data_sync_time).returns("19:15")
    MarketDataScheduler.sync!
    task = SolidQueue::RecurringTask.dynamic.sole
    assert_equal "15 19 * * 1-5 America/New_York", task.schedule

    Setting.stubs(:market_data_sync_time).returns("17:30")
    MarketDataScheduler.sync!
    changed = SolidQueue::RecurringTask.dynamic.sole
    assert_not_equal task.id, changed.id
    assert_equal "30 17 * * 1-5 America/New_York", changed.schedule
    changed.enqueue(at: Time.current)
    job = SolidQueue::Job.where(class_name: "ImportMarketDataJob").sole
    assert_equal [ { mode: "full", clear_cache: false } ], ActiveJob::Arguments.deserialize(job.arguments.fetch("arguments"))

    Setting.stubs(:market_data_sync_enabled?).returns(false)
    MarketDataScheduler.sync!
    assert_empty SolidQueue::RecurringTask.dynamic
  end

  test "drops a duplicate provider sync but accepts another family" do
    2.times { SyncAllProvidersJob.perform_later("first") }
    SyncAllProvidersJob.perform_later("second")

    assert_equal 2, SolidQueue::ReadyExecution.count
  end

  test "provider activity retries run after an overlapping fetch finishes" do
    providers = {
      QuestradeActivitiesFetchJob => questrade_accounts(:one),
      SnaptradeActivitiesFetchJob => snaptrade_accounts(:fidelity_401k)
    }

    providers.each do |job_class, account|
      job_class.any_instance.stubs(:perform)
      job_class.perform_later(account, start_date: 1.month.ago.to_date)
      running_fetch = SolidQueue::ReadyExecution.claim([ "default" ], 1, nil).sole
      retry_job = job_class.set(wait: 15.seconds).perform_later(account, start_date: 1.year.ago.to_date, retry_count: 1)

      travel 16.seconds do
        SolidQueue::ScheduledExecution.dispatch_next_batch(1)
        assert_empty SolidQueue::ReadyExecution.where(queue_name: "default")

        running_fetch.perform
        perform_next("default")
      end

      assert SolidQueue::Job.find_by!(active_job_id: retry_job.job_id).finished_at
    end
  end

  test "an unhandled failure schedules a delayed retry with the same job ID" do
    job = SyncHourlyJob.perform_later
    SyncHourlyJob.any_instance.stubs(:perform).raises("temporary")

    perform_next("scheduled")

    retry_job = SolidQueue::ScheduledExecution.sole.job
    assert_equal job.job_id, retry_job.active_job_id
    assert_operator retry_job.scheduled_at, :>, Time.current
  end

  test "exhausting the worker retry budget leaves a failed execution" do
    job = SyncHourlyJob.new
    job.exception_executions["solid_queue_retries"] = 25
    job.enqueue
    SyncHourlyJob.any_instance.stubs(:perform).raises("unrecoverable")

    assert_raises(RuntimeError) { perform_next("scheduled") }
    assert_equal job.job_id, SolidQueue::FailedExecution.sole.job.active_job_id
    assert_empty SolidQueue::ScheduledExecution.all
  end

  test "a job with worker retries disabled can still retry a deadlock" do
    MarketDataResetJob.perform_later
    MarketDataResetJob.any_instance.stubs(:perform).raises(ActiveRecord::Deadlocked)

    perform_next("scheduled")

    assert_equal "MarketDataResetJob", SolidQueue::ScheduledExecution.sole.job.class_name
  end

  test "an explicit retry opt-out leaves an inspectable failure" do
    DemoFamilyRefreshJob.perform_later
    DemoFamilyRefreshJob.any_instance.stubs(:perform).raises("failed")

    assert_raises(RuntimeError) { perform_next("scheduled") }

    assert_equal "DemoFamilyRefreshJob", SolidQueue::FailedExecution.sole.job.class_name
    assert_empty SolidQueue::ScheduledExecution.all
  end

  test "a reply waiting at a local model host's gate stays in line for as long as it waits" do
    Setting.ai_local_chat_first = true
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    chat = chats(:two)
    reply = chat.messages.create!(type: "AssistantMessage", content: "", ai_model: "qwen3-8b", status: :pending, created_at: 5.minutes.ago, updated_at: 4.minutes.ago)
    endpoint = Ai::Sequencer.chat_endpoint(chat.user)
    gate = Ai::Sequencer.gate_for(endpoint)
    worker = SolidQueue::Worker.new(queues: Ai::Routes.ai_queues, threads: 1)
    released = Queue.new

    stub_const(Ai::Gate::State, :TTL, 1.5.seconds) do
      run_worker_hooks(:start, worker)
      ahead = Thread.new { gate.hold(:interactive) { released.pop(timeout: 5) } }
      Timeout.timeout(5) { sleep 0.01 until gate.holders.any? }
      waiting = Thread.new { Ai::Sequencer.hold_for_chat(endpoint, user: chat.user, reply: reply.gate_id, on_place: ->(_waited) { }) { } }
      Timeout.timeout(5) { sleep 0.01 until gate.waiters.any? }
      first_expiry = Time.current + Ai::Gate::State::TTL
      Timeout.timeout(10) { sleep 0.05 until Time.current > first_expiry && BackgroundJobHealth.model_gate(endpoint)&.waiting?(reply.gate_id) }

      assert_not chat.handle_undelivered_response!(reply)
      assert_predicate reply.reload, :pending?
    ensure
      released << true
      [ ahead, waiting ].compact.each { _1.join(2) }
      run_worker_hooks(:exit, worker)
    end
  end

  test "only the worker that runs AI jobs publishes gate state, and only while it runs" do
    general = SolidQueue::Worker.new(queues: %w[scheduled high_priority default], threads: 1)
    ai = SolidQueue::Worker.new(queues: Ai::Routes.ai_queues, threads: 1)

    run_worker_hooks(:start, general)
    assert_not Ai::Sequencer.publishes_gates?

    run_worker_hooks(:start, ai)
    assert Ai::Sequencer.publishes_gates?

    run_worker_hooks(:exit, ai)
    assert_not Ai::Sequencer.publishes_gates?
  end

  private
    def run_worker_hooks(event, worker) = SolidQueue::Worker.lifecycle_hooks.fetch(event).each { _1.call(worker) }

    def perform_next(queue)
      SolidQueue::ReadyExecution.claim([ queue ], 1, nil).sole.perform
    end
end
