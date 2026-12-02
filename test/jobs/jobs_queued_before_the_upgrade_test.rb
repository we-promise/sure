require "test_helper"

# Jobs main queued under classes the AI plumbing replaced still run after the upgrade, with the
# arguments main gave them, and a rule run waiting on one ends once.
class JobsQueuedBeforeTheUpgradeTest < ActiveJob::TestCase
  setup do
    @family = families(:dylan_family)
    @transaction = @family.transactions.first
    use_ai_routes
    # As main's runner left it: the job counted, nothing else waited for.
    @rule_run = RuleRun.create!(rule: rules(:one), rule_name: "Rule", execution_type: "manual", status: "pending",
                                transactions_queued: 1, transactions_processed: 1, transactions_modified: 0,
                                pending_jobs_count: 1, executed_at: Time.current)
  end

  { AutoCategorizeJob => :categorize, AutoDetectMerchantsJob => :detect_merchants }.each do |job_class, feature|
    test "#{job_class.name} from main starts the #{feature} run for its rule run, without counting it again" do
      job_class.perform_now(@family, transaction_ids: [ @transaction.id ], rule_run_id: @rule_run.id)

      queued = enqueued_jobs.sole
      assert_equal "Ai::GenerationJob", queued["job_class"]
      feature_arg, args = ActiveJob::Arguments.deserialize(queued["arguments"])
      assert_equal feature, feature_arg.to_sym
      assert_equal @rule_run.id, args[:rule_run_id]
      assert_equal [ @transaction.id ], Ai::GenerationRun.find(args[:run_id]).items.pluck(:item_id)
      assert_equal 1, @rule_run.reload.pending_jobs_count, "main already counted this job"
    end

    test "#{job_class.name} from main ends its rule run once when the AI run ends" do
      stub_ai(feature, raises: Ai::Error::Refused.new("no"))

      perform_enqueued_jobs do
        job_class.perform_now(@family, transaction_ids: [ @transaction.id ], rule_run_id: @rule_run.id)
      end

      @rule_run.reload
      assert_equal 0, @rule_run.pending_jobs_count
      assert_not @rule_run.pending?, "the rule run doesn't stay pending"
    end

    test "#{job_class.name} from main ends its rule run as main did when AI is no longer set up: success, nothing changed" do
      use_no_ai

      job_class.perform_now(@family, transaction_ids: [ @transaction.id ], rule_run_id: @rule_run.id)

      assert_no_enqueued_jobs
      @rule_run.reload
      assert_equal "success", @rule_run.status
      assert_equal 0, @rule_run.pending_jobs_count
      assert_equal 0, @rule_run.transactions_modified
    end

    test "#{job_class.name} from main fails its rule run once when the #{feature} run can't be queued" do
      {
        "couldn't be queued" => -> { false },
        Errno::ECONNREFUSED.new.message => -> { raise Errno::ECONNREFUSED },
        "a bug" => -> { raise ArgumentError, "a bug" }
      }.each do |reason, refusal|
        @rule_run.update!(status: "pending", pending_jobs_count: 2, error_message: nil)
        tries = 0
        stub_enqueue = ->(*) { tries += 1; refusal.call }

        with_generation_enqueue(stub_enqueue) do
          perform_enqueued_jobs(only: job_class) do
            job_class.perform_later(@family, transaction_ids: [ @transaction.id ], rule_run_id: @rule_run.id)
          end
        end

        assert_equal 5, tries
        @rule_run.reload
        assert_equal "failed", @rule_run.status
        assert_equal 1, @rule_run.pending_jobs_count, "the run's other job is still out"
        assert_includes @rule_run.error_message, reason
        assert_empty Ai::GenerationRun.where(family: @family)
      end
    end

    test "#{job_class.name} from main reports its error, though no rule run waits on it" do
      with_generation_enqueue(->(*) { raise ArgumentError, "a bug" }) do
        assert_error_reported(ArgumentError) { job_class.perform_now(@family, transaction_ids: [ @transaction.id ]) }
      end
    end

    test "#{job_class.name} from main is dropped, not retried, when its family is gone" do
      job = job_class.new(@family, transaction_ids: [ @transaction.id ])
      data = job.serialize
      data["arguments"][0]["_aj_globalid"] = "gid://sure/Family/#{SecureRandom.uuid}"

      assert_no_enqueued_jobs { ActiveJob::Base.execute(data) }
    end
  end

  test "EnhanceProviderMerchantsJob from main starts a merchant enhancement, though main's lock is still set" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    key = ProviderMerchant::Enhancer.lock_key(@family)

    # main's controller sets the lock, then queues the job without merchant_ids.
    Rails.cache.write(key, true, expires_in: 10.minutes, unless_exist: true)
    Ai::GenerationRun.expects(:enqueue).with(:enhance_merchants, has_entries(family: @family)).returns(true)
    EnhanceProviderMerchantsJob.perform_now(@family)
    assert Rails.cache.exist?(key), "the run holds its own lock"
  end

  test "EnhanceProviderMerchantsJob's batch jobs from main start one run between them" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    key = ProviderMerchant::Enhancer.lock_key(@family)

    # main's first job left the number of batch jobs it queued in the lock.
    Rails.cache.write(key, 2, raw: true, expires_in: 10.minutes)
    Ai::GenerationRun.expects(:enqueue).with(:enhance_merchants, has_entries(family: @family)).once.returns(true)
    EnhanceProviderMerchantsJob.perform_now(@family, merchant_ids: [ "a" ])
    EnhanceProviderMerchantsJob.perform_now(@family, merchant_ids: [ "b" ])
  end

  test "WorkerAiHealthCheckJob from main queues the AI probes" do
    assert_enqueued_with(job: Ai::ProbeJob) { WorkerAiHealthCheckJob.perform_now }
  end

  test "WorkerAiHealthCheckJob from main raises, so it's retried, when the AI probes can't be queued" do
    Ai::ProbeJob.stubs(:perform_later).returns(false)

    assert_raises(ActiveJob::EnqueueError) { WorkerAiHealthCheckJob.perform_now }
  end

  private
    # Mocha can't run a block per call, and the tries must be counted.
    def with_generation_enqueue(stub)
      Ai::GenerationJob.singleton_class.define_method(:perform_later) { |*args, **options| stub.call(*args, **options) }
      yield
    ensure
      Ai::GenerationJob.singleton_class.remove_method(:perform_later)
    end
end
