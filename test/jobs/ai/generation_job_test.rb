require "test_helper"

class Ai::GenerationJobTest < ActiveJob::TestCase
  # Runs hold uuids; the tests name items by label.
  ID = Hash.new { |ids, label| ids[label] = Digest::UUID.uuid_v5(Digest::UUID::OID_NAMESPACE, label) }
  LABEL = ->(id) { ID.key(id) }

  # A requester over AiTestGeneration that records what the job tells it. Every id matches.
  class Requester
    include Ai::Requester
    ai_feature :detect_merchants

    class << self
      attr_accessor :log
    end

    def self.from_ai_job(window:, family_id:, **) = new(window, Family.find(family_id))

    def initialize(window, family)
      @window, @family = window, family
    end

    def ai_generation
      ids = @window.take_matching { _1 }
      return if ids.empty?

      transactions = ids.map { { id: _1, description: "SHOP #{LABEL.(_1)}", merchant: nil } }
      AiTestGeneration.new(transactions:, family: @family)
    end

    def apply_ai(result)
      self.class.log << [ :applied, @family.id, result.value[:merchants].map { LABEL.(_1[:transaction_id]) } ]
      result.value[:merchants].size
    end

    def ai_finished(count) = self.class.log << [ :finished, @family.id, count ]
    def ai_failed(error) = self.class.log << [ :failed, @family.id, error.class ]
  end

  setup do
    Requester.log = []
    Ai::Requesters.stubs(:fetch).returns(Requester)
    @family = families(:dylan_family)
    use_ai_routes
  end

  def run_queue
    until enqueued_jobs.empty?
      job = enqueued_jobs.shift
      ActiveJob::Base.execute(job.stringify_keys)
    end
  end

  # Ai::GenerationRun.undelivered compares with the database's clock, which travel_to doesn't move.
  def deliver_after_an_hour
    Ai::GenerationRun.update_all(updated_at: 61.minutes.ago)
    Ai::GenerationDeliveryJob.perform_now
    run_queue
  end

  # Moves every run's idle and delivery times back by `duration`, as the database sees them.
  def go_idle(duration)
    Ai::GenerationRun.update_all([ <<~SQL.squish, duration.to_i, duration.to_i ])
      updated_at = updated_at - make_interval(secs => ?),
      next_job = CASE WHEN next_job->>'delivered_at' IS NULL THEN next_job
                 ELSE jsonb_set(next_job, '{delivered_at}', to_jsonb((next_job->>'delivered_at')::timestamptz - make_interval(secs => ?))) END
    SQL
  end

  # Like run_queue, moving the clock to each job's scheduled time, so down marks expire as they would.
  def run_queue_in_time
    until enqueued_jobs.empty?
      job = enqueued_jobs.shift
      at = job[:at] || job["at"]
      travel_to Time.at(at) if at && at > Time.now.to_f
      ActiveJob::Base.execute(job.stringify_keys)
    end
  end

  test "runs one batch per job and enqueues the rest at the back, then finishes once" do
    use_ai_model_settings(batch_size: 2)
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a b c d e]), family: @family))
    assert_equal "ai_background", enqueued_jobs.first["queue_name"]
    run_queue

    assert_equal [ [ :applied, @family.id, %w[a b] ], [ :applied, @family.id, %w[c d] ], [ :applied, @family.id, %w[e] ],
                   [ :finished, @family.id, 5 ] ], Requester.log
    assert_equal 0, Ai::GenerationRun.count, "the run is deleted once the requester has heard"
  end

  test "each job carries a cursor and the last batch's leftovers, never the rest of the run" do
    use_ai_model_settings(batch_size: 2)
    AiTestGeneration.any_instance.stubs(:call).returns(
      Ai::Result.new(value: { merchants: [ { transaction_id: ID["a"], business_name: "A", business_url: "a.test" } ] },
                     remaining: [ { id: ID["b"] } ])
    )

    Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a b c d e]), family: @family))

    next_args = enqueued_jobs.sole["arguments"].second
    assert_equal 2, next_args["cursor"]
    assert_equal [ ID["b"] ], next_args["pending"]
    assert_not next_args.key?("ids")
  end

  test "a replayed job whose step committed stops, and the job it queued runs the next step" do
    use_ai_model_settings(batch_size: 2)
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at(*%w[a b c]))
    first = enqueued_jobs.shift.stringify_keys

    ActiveJob::Base.execute(first)
    ActiveJob::Base.execute(first)   # Sidekiq replays it: the worker died before the job was acknowledged

    assert_equal 1, enqueued_jobs.size, "the replay queued nothing"
    run_queue
    assert_equal [ [ :applied, @family.id, %w[a b] ], [ :applied, @family.id, %w[c] ], [ :finished, @family.id, 3 ] ], Requester.log
    assert_equal 2, requests.size
  end

  test "a copy of a step that a delivery replaced stops before calling the model, and leaves the run idle" do
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at("a"))
    original = enqueued_jobs.shift.stringify_keys
    go_idle(61.minutes)
    Ai::GenerationDeliveryJob.perform_now
    idle_since = Ai::GenerationRun.sole.updated_at

    ActiveJob::Base.execute(original)   # it was only waiting, and runs after its copy was delivered

    assert_empty requests
    assert_empty Requester.log
    assert_equal 1, enqueued_jobs.size, "only the delivered copy"
    assert_equal idle_since, Ai::GenerationRun.sole.updated_at
    run_queue
    assert_equal [ [ :applied, @family.id, %w[a] ], [ :finished, @family.id, 1 ] ], Requester.log
  end

  test "a job retried after a timeout keeps its job id, so it still owns its step" do
    Ai::DownMarks.stubs(:mark)
    stub_ai(:detect_merchants, raises: Ai::Error::Timeout)
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at("a"))
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys)
    assert_equal Ai::GenerationRun.sole.next_job["job_id"], enqueued_jobs.sole["job_id"]

    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    run_queue
    assert_equal [ [ :applied, @family.id, %w[a] ], [ :finished, @family.id, 1 ] ], Requester.log
  end

  test "a copy of a job that loses its step to another copy applies nothing and queues nothing" do
    use_ai_model_settings(batch_size: 2)
    stub_ai(:detect_merchants) do |request|
      Ai::GenerationRun.update_all(step: 1)   # the other copy commits step 0 while this one waits for its answer
      AiTestGeneration.answer(request)
    end

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a b c]), family: @family))
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys)

    assert_empty Requester.log
    assert_empty enqueued_jobs
    assert_equal 1, Ai::GenerationRun.count, "the other copy carries the run on"
  end

  test "a give-up that deadlocks leaves the run, so the retry gives up once" do
    stub_ai(:detect_merchants, raises: Ai::Error::Refused)
    attempts = 0
    Requester.define_method(:ai_failed) do |error|
      attempts += 1
      raise ActiveRecord::Deadlocked, "deadlock detected" if attempts == 1

      self.class.log << [ :failed, @family.id, error.class ]
    end
    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at("a"), family: @family))
    job = enqueued_jobs.shift.stringify_keys

    assert_raises(ActiveRecord::Deadlocked) { ActiveJob::Base.execute(job) }
    assert_equal 1, Ai::GenerationRun.count
    ActiveJob::Base.execute(job)

    assert_equal [ [ :failed, @family.id, Ai::Error::Refused ] ], Requester.log
    assert_equal 0, Ai::GenerationRun.count
  ensure
    Requester.define_method(:ai_failed) { |error| self.class.log << [ :failed, @family.id, error.class ] }
  end

  test "a job whose run already ended is dropped without telling the requester again" do
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    args = ai_run_args(:detect_merchants, ids: [ ID["a"] ], family: @family)
    Ai::GenerationRun.find(args[:run_id]).destroy

    assert_nothing_raised { Ai::GenerationJob.perform_now(:detect_merchants, args) }
    assert_empty Requester.log
    assert_empty requests
  end

  test "a job naming another family's run is dropped, and that run isn't read" do
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    args = ai_run_args(:detect_merchants, ids: [ ID["a"] ], family: families(:empty))

    assert_nothing_raised { Ai::GenerationJob.perform_now(:detect_merchants, args.merge(family_id: @family.id)) }
    assert_empty Requester.log
    assert_empty requests
    assert Ai::GenerationRun.exists?(args[:run_id]), "the other family's run is left alone"
  end

  test "each job marks its run as active, so the sweep keeps a run that is still moving" do
    use_ai_model_settings(batch_size: 1)
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    args = ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a b]), family: @family)
    run = Ai::GenerationRun.find(args[:run_id])
    run.update_columns(updated_at: 8.days.ago)

    Ai::GenerationJob.perform_now(:detect_merchants, args)

    assert_in_delta Time.current, run.reload.updated_at, 1.minute
    Ai::GenerationRun.sweep
    assert Ai::GenerationRun.exists?(run.id)
  end

  test "once a batch was answered, a later batch whose answers are unusable is skipped, not the run" do
    use_ai_model_settings(batch_size: 1)
    stub_ai(:detect_merchants) do |request|
      raise Ai::Error::InvalidOutput, "garbage" if request.input.include?("SHOP b")

      AiTestGeneration.answer(request)
    end

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a b c]), family: @family))
    run_queue

    assert_equal [ [ :applied, @family.id, %w[a] ], [ :applied, @family.id, [] ], [ :applied, @family.id, %w[c] ],
                   [ :finished, @family.id, 2 ] ], Requester.log
  end

  test "a next batch that can't be queued stays saved in the run, and delivery queues it" do
    use_ai_model_settings(batch_size: 1)
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    Ai::GenerationJob.any_instance.stubs(:enqueue).returns(false)

    Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a b]), family: @family))

    assert_equal [ [ :applied, @family.id, %w[a] ] ], Requester.log, "no give-up"
    run = Ai::GenerationRun.sole
    assert_equal 1, run.next_job.dig("args", "step")

    Ai::GenerationJob.any_instance.unstub(:enqueue)
    deliver_after_an_hour
    assert_equal [ [ :applied, @family.id, %w[a] ], [ :applied, @family.id, %w[b] ], [ :finished, @family.id, 2 ] ], Requester.log
  end

  test "a job that dies during its step leaves the step saved, and delivery runs it again after an hour" do
    use_ai_model_settings(batch_size: 2)
    stub_ai(:detect_merchants) { raise Interrupt }   # the worker is killed while the model answers
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at(*%w[a b c]))

    assert_raises(Interrupt) { ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) }
    assert_equal 0, Ai::GenerationRun.sole.next_job.dig("args", "step"), "the step's job stays saved until the step commits"

    Ai::GenerationDeliveryJob.perform_now
    assert_empty enqueued_jobs, "not within the hour: the step may still be running"

    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    deliver_after_an_hour
    assert_equal [ [ :applied, @family.id, %w[a b] ], [ :applied, @family.id, %w[c] ], [ :finished, @family.id, 3 ] ], Requester.log
  end

  test "a job left waiting in the queue across the delivery passes runs its step once, and the run isn't given up" do
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at("a"))

    12.times do   # half a day behind a backlog, a delivery pass each hour
      go_idle(61.minutes)
      Ai::GenerationDeliveryJob.perform_now
      Ai::GenerationRun.sweep
    end

    assert_equal [ 1, 2, 3 ], DebugLogEntry.where(category: "ai", level: "warn").map { _1.metadata["deliveries"] }.sort,
                 "delivered after 1, 3 and 7 hours, backing off"
    assert_equal 4, enqueued_jobs.size, "the job and three copies"
    run_queue

    assert_equal 1, requests.size, "only the latest copy called the model"
    assert_equal [ [ :applied, @family.id, %w[a] ], [ :finished, @family.id, 1 ] ], Requester.log
    assert_equal 0, Ai::GenerationRun.count
  end

  test "a job the queue lost is delivered after an hour, and the run finishes once" do
    use_ai_model_settings(batch_size: 2)
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at(*%w[a b c]))
    enqueued_jobs.clear   # Redis lost it

    Ai::GenerationDeliveryJob.perform_now
    assert_empty enqueued_jobs, "not within the hour"
    go_idle(61.minutes)
    Ai::GenerationDeliveryJob.perform_now
    run_queue

    assert_equal [ [ :applied, @family.id, %w[a b] ], [ :applied, @family.id, %w[c] ], [ :finished, @family.id, 3 ] ], Requester.log
    assert_equal 2, requests.size
    assert_equal 0, Ai::GenerationRun.count
  end

  test "a step no job runs for a week is given up by the sweep, and the requester hears once" do
    Ai::GenerationJob.any_instance.stubs(:enqueue).returns(true)   # the queue takes each copy and loses it
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at("a"))

    go_idle(6.days)
    Ai::GenerationDeliveryJob.perform_now
    assert_equal 0, Ai::GenerationRun.sweep, "not yet a week"
    go_idle(2.days)

    assert_equal 1, Ai::GenerationRun.sweep
    assert_equal [ [ :failed, @family.id, Ai::GenerationJob::Undelivered ] ], Requester.log
    assert_equal 0, Ai::GenerationRun.count
    assert DebugLogEntry.exists?(category: "ai", level: "error", family: @family)
  end

  test "a run whose copy starts before the sweep takes its lock isn't given up" do
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at("a"))
    go_idle(8.days)
    loaded = Ai::GenerationRun.sole   # as the sweep loaded it
    Ai::GenerationRun.sole.touch      # a copy starts its step

    assert_not loaded.give_up_idle(7.days)
    assert_empty Requester.log
    assert Ai::GenerationRun.exists?(loaded.id)
  end

  test "two deliveries at once deliver once" do
    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at("a"))
    enqueued_jobs.clear
    go_idle(2.hours)
    copies = Ai::GenerationRun.undelivered.to_a + Ai::GenerationRun.undelivered.to_a   # loaded by two delivery jobs

    copies.each(&:redeliver)

    assert_equal 1, enqueued_jobs.size
    assert_equal 1, Ai::GenerationRun.sole.next_job["deliveries"]
  end

  test "a busy local host puts the step back on its queue in 5 to 15 seconds, on the same window, with no delivery or step counted" do
    use_ai_model_settings(batch_size: 2)
    busy = true
    stub_ai(:detect_merchants) { busy ? raise(Ai::Error::Busy, "full") : AiTestGeneration.answer(_1) }
    args = Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: ID.values_at(*%w[a b c])) && enqueued_jobs.shift
    run = Ai::GenerationRun.sole

    freeze_time do
      ActiveJob::Base.execute(args.stringify_keys)

      requeued = enqueued_jobs.sole
      assert_includes (5.seconds.from_now.to_f..15.seconds.from_now.to_f), requeued["scheduled_at"].then { Time.iso8601(_1).to_f }
      assert_equal args["arguments"], requeued["arguments"], "the same step and window"
    end
    assert_empty Requester.log
    assert_equal 0, run.reload.step
    assert_nil run.next_job["deliveries"], "not a delivery"

    busy = false
    run_queue

    assert_equal [ [ :applied, @family.id, %w[a b] ], [ :applied, @family.id, %w[c] ], [ :finished, @family.id, 3 ] ], Requester.log
  end

  test "a busy host doesn't spend a job's retries" do
    calls = 0
    stub_ai(:detect_merchants) { (calls += 1) <= 6 ? raise(Ai::Error::Busy, "full") : raise(Ai::Error::Timeout, "slow") }

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))
    7.times { ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) }

    assert_empty Requester.log, "six Busy re-enqueues and a timeout are still within the five retries"
    assert_equal 1, enqueued_jobs.size
  end

  test "a busy host between timeouts keeps the timeout count: the fifth timeout still gives up" do
    Ai::DownMarks.stubs(:mark)
    errors = [ Ai::Error::Timeout, Ai::Error::Timeout, Ai::Error::Timeout, Ai::Error::Timeout, Ai::Error::Busy, Ai::Error::Timeout ]
    stub_ai(:detect_merchants) { raise errors.shift, "again" }

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))
    6.times { ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) }

    assert_equal [ [ :failed, @family.id, Ai::Error::Timeout ] ], Requester.log
    assert_empty enqueued_jobs
  end

  test "a busy host's job the queue refuses tells the requester, as a refused retry does" do
    stub_ai(:detect_merchants, raises: Ai::Error::Busy.new("full"))
    Ai::GenerationJob.any_instance.stubs(:enqueue).returns(false)

    Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))

    assert_equal [ [ :failed, @family.id, Ai::Error::Busy ] ], Requester.log
  end

  test "a feature that became unavailable is discarded, and the requester hears once" do
    use_no_ai
    Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))

    assert_equal [ [ :failed, @family.id, Ai::Error::Unavailable ] ], Requester.log
  end

  test "invalid output on every route is discarded" do
    stub_ai(:detect_merchants, raises: Ai::Error::InvalidOutput.new("no"))

    Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))

    assert_equal [ [ :failed, @family.id, Ai::Error::InvalidOutput ] ], Requester.log
  end

  test "a timeout is retried later on the same window, and the requester hears only when the retries run out" do
    stub_ai(:detect_merchants, raises: Ai::Error::Timeout.new("slow"))

    args = ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a b c]), family: @family)
    assert_enqueued_jobs 1, only: Ai::GenerationJob do
      Ai::GenerationJob.perform_now(:detect_merchants, args)
    end
    assert_empty Requester.log
    assert_equal args, ActiveJob::Arguments.deserialize(enqueued_jobs.sole["arguments"]).second, "the retry reads the same window"
  end

  test "a retry that can't be queued tells the requester instead of leaving it waiting" do
    stub_ai(:detect_merchants, raises: Ai::Error::Timeout.new("slow"))
    Ai::GenerationJob.any_instance.stubs(:enqueue).returns(false)   # the queue refuses the retry

    Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))

    assert_equal [ [ :failed, @family.id, Ai::Error::Timeout ] ], Requester.log
  end

  test "a retry whose enqueue raises tells the requester instead of leaving it waiting" do
    stub_ai(:detect_merchants, raises: Ai::Error::Timeout.new("slow"))
    Ai::GenerationJob.any_instance.stubs(:enqueue).raises(Redis::CannotConnectError, "queue down")

    Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))

    assert_equal [ [ :failed, @family.id, Ai::Error::Timeout ] ], Requester.log
  end

  test "a timeout that outlasts every retry tells the requester once" do
    Ai::DownMarks.stubs(:mark)
    stub_ai(:detect_merchants, raises: Ai::Error::Timeout.new("slow"))

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))
    run_queue

    assert_equal [ [ :failed, @family.id, Ai::Error::Timeout ] ], Requester.log
  end

  test "a job that finds every route marked down waits the mark out, without spending one of its five tries" do
    requests = stub_ai(:detect_merchants, raises: Ai::Error::Timeout.new("slow"))

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))
    run_queue_in_time

    assert_equal 5, requests.size, "each of the five tries reached the provider"
    assert_equal [ [ :failed, @family.id, Ai::Error::Timeout ] ], Requester.log
  end

  test "a job that only ever finds its routes marked down gives up through the requester, without a request" do
    Ai::DownMarks.stubs(:state).returns(:passing)
    stub_ai(:detect_merchants) { flunk "no route should be called" }

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))
    runs = 0
    until enqueued_jobs.empty?
      runs += 1
      ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys)
    end

    assert_equal Ai::GenerationJob::MARKED_DOWN_WAITS, runs, "a mark is waited out up to its own limit, not the five tries"
    assert_equal [ [ :failed, @family.id, Ai::Error::MarkedDown ] ], Requester.log
  end

  test "any other error ends the run and tells the requester once" do
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    Requester.any_instance.stubs(:apply_ai).raises(ActiveRecord::StatementInvalid, "connection lost")

    assert_no_enqueued_jobs only: Ai::GenerationJob do
      Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a]), family: @family))
    end
    assert_equal [ [ :failed, @family.id, ActiveRecord::StatementInvalid ] ], Requester.log
  end

  test "a job whose family was deleted while it waited is dropped, not retried" do
    requests = stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    assert_nothing_raised do
      Ai::GenerationJob.perform_now(:detect_merchants, { ids: ID.values_at(*%w[a]), family_id: SecureRandom.uuid })
    end
    assert_empty Requester.log
    assert_empty requests
  end

  test "a stale job for a feature no longer registered drops once, quietly" do
    Ai::Requesters.stubs(:fetch).raises(KeyError)

    assert_nothing_raised do
      # A queued job carries its queue; a new one would ask the routes for the gone feature's.
      Ai::GenerationJob.set(queue: "ai_background").perform_now(:retirement_planner, { ids: ID.values_at(*%w[a]), family_id: @family.id })
    end
  end

  # Fairness: on one AI thread against a cloud endpoint, two families'
  # large runs take turns, so each gets its first result before either finishes.
  test "two families' runs on one thread each get a result before either finishes" do
    other = families(:empty)
    use_ai_model_settings(batch_size: 2)
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[a1 a2 a3 a4 a5 a6]), family: @family))
    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ID.values_at(*%w[b1 b2 b3 b4 b5 b6]), family: other))
    run_queue

    first_applied = ->(family) { Requester.log.index { _1[0] == :applied && _1[1] == family.id } }
    finished = ->(family) { Requester.log.index { _1[0] == :finished && _1[1] == family.id } }
    assert_operator first_applied.(other), :<, finished.(@family)
    assert_operator first_applied.(@family), :<, finished.(other)
  end
end
