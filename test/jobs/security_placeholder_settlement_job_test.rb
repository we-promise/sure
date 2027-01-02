require "test_helper"

class SecurityPlaceholderSettlementJobTest < ActiveJob::TestCase
  setup do
    @placeholder = Security.create!(ticker: "STLX", offline: true, offline_reason: "resolution_pending")
    @listed = Security.create!(ticker: "STLX", exchange_operating_mic: "XNAS")
  end

  test "merges a pending placeholder into the listed security" do
    SecurityPlaceholderSettlementJob.perform_now(@placeholder.id, @listed.id)

    assert_not Security.exists?(@placeholder.id)
  end

  test "skips a placeholder that was settled another way before the job ran" do
    @placeholder.update!(offline: false, offline_reason: nil)

    SecurityPlaceholderSettlementJob.perform_now(@placeholder.id, @listed.id)

    assert Security.exists?(@placeholder.id)
  end

  test "merges a placeholder left for an exchange only into a listing on that exchange" do
    @placeholder.update!(exchange_operating_mic: "XSWX")
    listed = Security.create!(ticker: "STLX.SW", exchange_operating_mic: "XSWX")

    SecurityPlaceholderSettlementJob.perform_now(@placeholder.id, @listed.id)
    assert Security.exists?(@placeholder.id)

    SecurityPlaceholderSettlementJob.perform_now(@placeholder.id, listed.id)
    assert_not Security.exists?(@placeholder.id)
  end

  test "does nothing when either security is gone" do
    @placeholder.destroy!

    assert_nothing_raised { SecurityPlaceholderSettlementJob.perform_now(@placeholder.id, @listed.id) }
  end

  test "enqueue waits for the surrounding transaction and is dropped when it rolls back" do
    ApplicationRecord.transaction do
      SecurityPlaceholderSettlementJob.enqueue(@placeholder, @listed)
      assert_no_enqueued_jobs only: SecurityPlaceholderSettlementJob
    end
    assert_enqueued_with(job: SecurityPlaceholderSettlementJob, args: [ @placeholder.id, @listed.id ])

    assert_no_enqueued_jobs only: SecurityPlaceholderSettlementJob do
      ApplicationRecord.transaction do
        SecurityPlaceholderSettlementJob.enqueue(@placeholder, @listed)
        raise ActiveRecord::Rollback
      end
    end
  end

  # perform_later raises most adapter errors, but turns ActiveJob::EnqueueError
  # into a false return.
  test "a settlement that cannot be queued is recorded instead of raised" do
    [ StandardError, ActiveJob::EnqueueError ].each do |error_class|
      SecurityPlaceholderSettlementJob.queue_adapter.stubs(:enqueue).raises(error_class, "queue unavailable")

      assert_difference -> { DebugLogEntry.where(category: "security_resolution", level: "error").count }, 1, error_class.name do
        ApplicationRecord.transaction { SecurityPlaceholderSettlementJob.enqueue(@placeholder, @listed) }
      end

      failure = DebugLogEntry.where(category: "security_resolution").recent.first
      assert_includes failure.message, "#{error_class} - queue unavailable"
      assert_nil failure.family, "no family is known outside a request"
      assert_equal({ "placeholder_id" => @placeholder.id, "security_id" => @listed.id, "ticker" => "STLX" }, failure.metadata)
    end
  end
end
