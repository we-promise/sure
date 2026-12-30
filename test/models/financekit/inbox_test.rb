require "test_helper"
require_relative "../../support/financekit_test_helper"

class Financekit::InboxTest < ActiveSupport::TestCase
  include FinancekitTestHelper
  include ActiveJob::TestHelper

  setup { financekit_setup }

  test "capture chunks are accepted contiguously and applied atomically after final chunk" do
    capture_id = SecureRandom.uuid
    first_payload = financekit_payload(events: [])
    first_payload.merge!("capture_id" => capture_id, "chunk_index" => 0, "chunk_count" => 2)
    first, first_raw = accept_batch(first_payload)
    first_digest = Digest::SHA256.hexdigest(first_raw)

    assert_not Financekit::Processor.new(@item).apply_next!
    assert_equal "accepted", first.reload.status

    second_payload = financekit_payload(sequence: 2, predecessor_digest: first_digest, events: [])
    second_payload.merge!("capture_id" => capture_id, "chunk_index" => 1, "chunk_count" => 2)
    second, = accept_batch(second_payload)
    FinancekitInboxJob.perform_now(@item.id)

    assert_equal "applied", first.reload.status
    assert_equal "applied", second.reload.status
    assert_equal 3, @item.reload.next_sequence
  end

  test "a payload body that is not a JSON object is rejected before the idempotency check" do
    error = assert_raises(Financekit::Error) do
      FinancekitBatch.accept!(@item, "[]", idempotency_key: SecureRandom.uuid)
    end

    assert_equal "invalid_payload", error.code
    assert_equal 422, error.status
  end

  test "capture cannot begin at a later chunk" do
    payload = financekit_payload(events: [])
    payload.merge!("chunk_index" => 1, "chunk_count" => 2)

    error = assert_raises(Financekit::Error) { accept_batch(payload) }
    assert_equal "capture_conflict", error.code
  end

  test "an oversized capture is rejected before filling the inbox" do
    payload = financekit_payload(events: []).merge("chunk_count" => Financekit::MAX_QUEUED + 1)

    assert_no_difference "FinancekitBatch.count" do
      error = assert_raises(Financekit::Error) { accept_batch(payload) }
      assert_equal "capture_limit", error.code
      assert_equal 413, error.status
    end
    assert_equal "active", @item.reload.status
  end

  test "a bad predecessor inside a capture rolls back all of its ledger changes" do
    first_payload = financekit_payload.merge("chunk_count" => 2)
    first, = accept_batch(first_payload)
    second_payload = financekit_payload(sequence: 2, predecessor_digest: "0" * 64, events: [])
      .merge("capture_id" => first.capture_id, "chunk_index" => 1, "chunk_count" => 2)
    second, = accept_batch(second_payload)

    assert_not Financekit::Processor.new(@item).apply_next!

    assert_empty @source.account.entries.reload
    assert_empty @source.financekit_balance_observations.reload
    assert_equal "revoked", first.reload.status
    assert_equal "failed", second.reload.status
    assert_equal "predecessor_conflict", second.error_code
    assert_equal 1, @item.reload.next_sequence
    assert_equal "repair_required", @item.status
  end

  test "a later chunk failure waits for its retry deadline before reapplying the capture" do
    first_payload = financekit_payload(events: []).merge("chunk_count" => 2)
    first, = accept_batch(first_payload)
    second_payload = financekit_payload(sequence: 2, predecessor_digest: first.payload_digest)
      .merge("capture_id" => first.capture_id, "chunk_index" => 1, "chunk_count" => 2)
    second, = accept_batch(second_payload)
    Account::ProviderImportAdapter.any_instance.stubs(:update_balance)
      .raises(ActiveRecord::RecordInvalid.new(Account.new))
    Rails.error.stubs(:report)

    assert_not Financekit::Processor.new(@item).apply_next!
    assert_equal 1, second.reload.attempts
    deadline = second.retry_at
    Financekit::MAX_ATTEMPTS.times { assert_not Financekit::Processor.new(@item).apply_next! }
    assert_equal 1, second.reload.attempts
    assert_equal "active", @item.reload.status
    assert @item.authenticate_credential?(@credential)
    assert_empty @source.account.entries.reload

    Account::ProviderImportAdapter.any_instance.unstub(:update_balance)
    travel_to deadline
    assert Financekit::Processor.new(@item).apply_next!
    assert_equal "applied", first.reload.status
    assert_equal "applied", second.reload.status
    assert_equal 1, @source.account.entries.reload.count
  end

  test "repeated delivery returns the original receipt without another batch" do
    payload = financekit_payload
    original, raw = accept_batch(payload)
    accepted_receipt = original.receipt
    assert Financekit::Processor.new(@item).apply_next!

    assert_no_difference "FinancekitBatch.count" do
      repeated = FinancekitBatch.accept!(@item, raw, claimed_digest: original.payload_digest,
        idempotency_key: payload.fetch("batch_id"))
      assert_equal original.id, repeated.id
      assert_equal accepted_receipt.except(:status, :applied_at), repeated.receipt.except(:status, :applied_at)
      assert_equal "applied", repeated.receipt.fetch(:status)
    end
  end

  test "same batch ID or stream position with different bytes is rejected" do
    payload = financekit_payload
    original, = accept_batch(payload)
    payload["events"] = []

    error = assert_raises(Financekit::Error) { accept_batch(payload) }
    assert_equal "batch_conflict", error.code

    collision = financekit_payload
    error = assert_raises(Financekit::Error) { accept_batch(collision) }
    assert_equal "sequence_conflict", error.code
    assert_equal "accepted", original.reload.status
  end

  test "a permanent stream failure requires explicit repair and revokes following batches" do
    first, = accept_batch
    second_payload = financekit_payload(sequence: 2, predecessor_digest: "0" * 64, events: [])
    second, = accept_batch(second_payload)
    FinancekitInboxJob.perform_now(@item.id)

    assert_equal "applied", first.reload.status
    assert_equal "failed", second.reload.status
    assert_equal "predecessor_conflict", second.error_code
    assert_equal "repair_required", @item.reload.status
    assert_nil @item.credential_digest
  end

  test "unexpected processing errors are reported before retry" do
    batch, = accept_batch
    error = RuntimeError.new("financekit importer exploded")
    Financekit::Payload.stubs(:validate_batch!).raises(error)
    Rails.error.expects(:report).with(error, handled: true,
      context: { financekit_item_id: @item.id, batch_id: batch.batch_id })

    assert_not Financekit::Processor.new(@item).apply_next!

    assert_equal "accepted", batch.reload.status
    assert_equal "processing_error", batch.error_code
  end

  test "a record validation failure retries instead of fencing the publisher" do
    batch, = accept_batch
    Financekit::Payload.stubs(:validate_batch!).raises(ActiveRecord::RecordInvalid.new(Account.new))
    Rails.error.stubs(:report)

    assert_not Financekit::Processor.new(@item).apply_next!

    assert_equal "accepted", batch.reload.status
    assert_equal "import_validation", batch.error_code
    assert_equal 1, batch.attempts
    assert_not_nil batch.retry_at
    # The publisher keeps uploading: a background wake cannot reissue a
    # credential, so a single unlucky save must not clear it.
    assert_equal "active", @item.reload.status
    assert_not_nil @item.credential_digest
  end

  test "a persistent record validation failure still fences after the bounded attempts" do
    batch, = accept_batch
    Financekit::Payload.stubs(:validate_batch!).raises(ActiveRecord::RecordInvalid.new(Account.new))
    Rails.error.stubs(:report)

    Financekit::MAX_ATTEMPTS.times do
      batch.reload.update_columns(retry_at: nil)
      Financekit::Processor.new(@item).apply_next!
    end

    assert_equal "failed", batch.reload.status
    assert_equal "import_validation", batch.error_code
    assert_equal Financekit::MAX_ATTEMPTS, batch.attempts
    assert_equal "repair_required", @item.reload.status
    assert_nil @item.credential_digest
  end

  test "draining a backlog fans downstream work out once, not once per capture" do
    first, first_raw = accept_batch
    second, = accept_batch(financekit_payload(sequence: 2,
      predecessor_digest: Digest::SHA256.hexdigest(first_raw), events: []))

    # Two captures, one fan-out: transfer matching scans the whole family and
    # costs the same whether one capture or fifty just landed.
    Family.any_instance.expects(:auto_match_transfers!).once.returns(nil)

    FinancekitInboxJob.perform_now(@item.id)

    assert_equal "applied", first.reload.status
    assert_equal "applied", second.reload.status
    assert_not_nil first.downstream_completed_at
    assert_not_nil second.downstream_completed_at
    assert_not_nil @item.reload.last_downstream_at
  end

  test "a multi-chunk capture fans downstream work out once, not once per chunk" do
    capture_id = SecureRandom.uuid
    first_payload = financekit_payload(events: [])
    first_payload.merge!("capture_id" => capture_id, "chunk_index" => 0, "chunk_count" => 2)
    first, first_raw = accept_batch(first_payload)
    second_payload = financekit_payload(sequence: 2, predecessor_digest: Digest::SHA256.hexdigest(first_raw),
      events: [])
    second_payload.merge!("capture_id" => capture_id, "chunk_index" => 1, "chunk_count" => 2)
    second, = accept_batch(second_payload)

    # Completing only the last chunk left the earlier ones for the recovery
    # sweep, which then repeated the whole fan-out inside the same job run.
    Family.any_instance.expects(:auto_match_transfers!).once.returns(nil)

    FinancekitInboxJob.perform_now(@item.id)

    assert_not_nil first.reload.downstream_completed_at
    assert_not_nil second.reload.downstream_completed_at
  end

  test "the rules run after a capture warms Reports once they finish" do
    batch, = accept_batch
    assert Financekit::Processor.new(@item).apply_next!.present?

    assert_enqueued_with(job: ApplyRulesJob, args: [ @item.family, { warm_reports: true } ]) do
      Financekit::Downstream.new(@item, FinancekitBatch.where(id: batch.id)).perform!
    end
  end

  test "downstream work matches transfers from the earliest date the capture changed" do
    account = @source.account
    account.syncs.destroy_all
    later = financekit_events.last.deep_dup
    later["transaction"].merge!("source_id" => SecureRandom.uuid, "transacted_at" => "2026-09-05T18:00:00Z",
      "posted_at" => "2026-09-05T19:00:00Z")
    accept_batch(financekit_payload(events: financekit_events + [ later ]))

    Family.any_instance.expects(:auto_match_transfers!).with(on_or_after: Date.new(2026, 9, 1)).once

    FinancekitInboxJob.perform_now(@item.id)

    assert_equal Date.new(2026, 9, 1), account.syncs.reload.sole.match_transfers_from
    assert_nil account.syncs.sole.window_start_date, "balances are rebuilt in full"
  end

  test "each account syncs from its own earliest date and the family matches from the first" do
    second = map_second_source!
    uploaded_accounts = [ @source.account, second.account ]
    uploaded_accounts.each { |account| account.syncs.destroy_all }
    later = financekit_events.last.deep_dup
    later["transaction"].merge!("source_id" => SecureRandom.uuid, "source_account_id" => second.source_id,
      "lineage_id" => second.financekit_account_lineage_id, "mapping_version" => second.mapping_version,
      "transacted_at" => "2026-09-05T18:00:00Z", "posted_at" => "2026-09-05T19:00:00Z")
    accept_batch(financekit_payload(events: [ financekit_events.last, later ]))

    Family.any_instance.expects(:auto_match_transfers!).with(on_or_after: Date.new(2026, 9, 1)).once

    FinancekitInboxJob.perform_now(@item.id)

    assert_equal [ Date.new(2026, 9, 1), Date.new(2026, 9, 5) ],
      uploaded_accounts.map { |account| account.syncs.reload.sole.match_transfers_from }
  end

  test "an uploaded transaction matches one a few days before the earliest date" do
    inflow = accounts(:depository).entries.create!(name: "Card payment", amount: "-12.34", currency: "USD",
      date: Date.new(2026, 8, 29), entryable: Transaction.new)
    accept_batch

    FinancekitInboxJob.perform_now(@item.id)

    outflow = @source.account.entries.find_by!(source: "financekit")
    assert Transfer.exists?(inflow_transaction_id: inflow.entryable_id, outflow_transaction_id: outflow.entryable_id)
  end

  test "downstream work leaves out the dates of captures already handled" do
    account = @source.account
    first = accept_and_apply
    account.syncs.destroy_all
    later = financekit_events.last.deep_dup
    later["transaction"].merge!("source_id" => SecureRandom.uuid, "transacted_at" => "2026-09-05T18:00:00Z",
      "posted_at" => "2026-09-05T19:00:00Z")
    accept_batch(financekit_payload(sequence: 2, predecessor_digest: first.payload_digest, events: [ later ]))

    Family.any_instance.expects(:auto_match_transfers!).with(on_or_after: Date.new(2026, 9, 5)).once

    FinancekitInboxJob.perform_now(@item.id)

    assert_equal Date.new(2026, 9, 5), account.syncs.reload.sole.match_transfers_from
  end

  test "a capture without transactions still syncs the account's balance" do
    account = @source.account
    account.syncs.destroy_all
    accept_batch(financekit_payload(events: financekit_events.first(2)))

    Family.any_instance.expects(:auto_match_transfers!).with(on_or_after: Date.current).once

    FinancekitInboxJob.perform_now(@item.id)

    assert_equal Date.current, account.syncs.reload.sole.match_transfers_from
  end

  test "a capture joining a sync that is already queued leaves it matching every transfer" do
    account = @source.account
    account.syncs.destroy_all
    queued = account.sync_later
    accept_batch

    FinancekitInboxJob.perform_now(@item.id)

    assert_equal queued, account.syncs.reload.sole
    assert_nil queued.reload.match_transfers_from
  end

  test "overlapping downstream workers fan out once" do
    batch, = accept_batch
    assert Financekit::Processor.new(@item).apply_next!.present?
    # Both snapshot the same incomplete ids before either performs, which is how
    # a per-upload job and the periodic sweep overlap in production.
    first = Financekit::Downstream.new(@item, FinancekitBatch.where(id: batch.id))
    second = Financekit::Downstream.new(@item, FinancekitBatch.where(id: batch.id))
    Family.any_instance.expects(:auto_match_transfers!).once.returns(nil)

    first.perform!
    second.perform!

    assert_not_nil batch.reload.downstream_completed_at
  end

  test "a failure writing publisher health leaves the batches for recovery" do
    batch, = accept_batch
    assert Financekit::Processor.new(@item).apply_next!.present?
    FinancekitItem.any_instance.stubs(:update!).raises(ActiveRecord::StatementInvalid.new("health write failed"))

    enqueued_before = enqueued_jobs.size
    Financekit::Downstream.new(@item, FinancekitBatch.where(id: batch.id)).perform!

    # Completing the batch without the health write would hide it from the
    # recovery sweep, which only looks for incomplete batches. Rolling it back
    # has to take the scheduling with it, or recovery redoes work already
    # queued and a second RuleRun is recorded for the same capture.
    assert_nil batch.reload.downstream_completed_at
    assert_nil FinancekitItem.find(@item.id).last_downstream_at
    assert_equal enqueued_before, enqueued_jobs.size,
      "rolled-back downstream work must not leave jobs queued"
  end

  test "the sweep recovers a backlog without materializing batch rows" do
    first = accept_and_apply
    second = accept_and_apply(financekit_payload(sequence: 2, predecessor_digest: first.payload_digest,
      events: []))
    FinancekitBatch.where(id: [ first.id, second.id ]).update_all(downstream_completed_at: nil)

    # A pending batch still carries its payload bytes, so the recovery sweep
    # must work from ids: loading the rows puts the whole backlog in memory.
    loaded = 0
    counter = ->(_name, _start, _finish, _id, payload) do
      loaded += payload[:record_count].to_i if payload[:class_name] == "FinancekitBatch"
    end
    ActiveSupport::Notifications.subscribed(counter, "instantiation.active_record") do
      FinancekitInboxJob.perform_now
    end

    assert_equal 0, loaded, "recovery sweep materialized #{loaded} FinancekitBatch rows"
    assert_not_nil first.reload.downstream_completed_at
    assert_not_nil second.reload.downstream_completed_at
  end

  test "the sweep recovers a bounded backlog in the publisher's own order" do
    first = accept_and_apply
    second = accept_and_apply(financekit_payload(sequence: 2, predecessor_digest: first.payload_digest,
      events: []))
    FinancekitBatch.where(id: [ first.id, second.id ]).update_all(downstream_completed_at: nil)

    # One batch per pass, so the pass has to choose. Without an order Postgres
    # may return either, and the choice decides which capture waits for the
    # next sweep.
    stub_const(Financekit, :MAX_QUEUED, 1) { FinancekitInboxJob.perform_now }

    assert_not_nil first.reload.downstream_completed_at
    assert_nil second.reload.downstream_completed_at
  end

  test "the sweep recovers applied batches whose downstream work was lost" do
    batch = accept_and_apply
    batch.update_columns(downstream_completed_at: nil)
    @item.update_columns(last_downstream_at: nil)

    FinancekitInboxJob.perform_now

    assert_not_nil batch.reload.downstream_completed_at
    assert_not_nil @item.reload.last_downstream_at
  end

  test "payload bytes are removed after the bounded replay window" do
    batch = accept_and_apply
    batch.update_columns(updated_at: 8.days.ago)

    FinancekitInboxJob.perform_now

    assert_nil batch.reload.payload
    assert_equal "applied", batch.status
    assert_not_nil batch.payload_digest
  end

  test "payload bytes from permanently failed batches are removed after the bounded replay window" do
    first, = accept_batch
    second, = accept_batch(financekit_payload(sequence: 2, predecessor_digest: "0" * 64, events: []))
    FinancekitInboxJob.perform_now(@item.id)
    second.update_columns(updated_at: 8.days.ago)

    FinancekitInboxJob.perform_now

    assert_equal "applied", first.reload.status
    assert_equal "failed", second.reload.status
    assert_nil second.payload
    assert_not_nil second.payload_digest
  end
  test "future transaction status remains source-only instead of failing the stream" do
    payload = financekit_payload
    transaction = payload.fetch("events").find { |event| event["kind"] == "transaction_upsert" }.fetch("transaction")
    transaction["status"] = "unknown"

    batch = accept_and_apply(payload)

    assert_equal "applied", batch.status
    assert_equal "active", @item.reload.status
    assert_empty @source.account.entries
    assert_equal "unknown", @source.financekit_transactions.find_by!(source_id: @transaction_id).status
  end

  private
    def map_second_source!
      source_id = SecureRandom.uuid
      @item.update!(status: "repair_required",
        consent: @item.consent.merge("selected_source_account_ids" => [ @source_id, source_id ]))
      second = FinancekitAccount.map!(@item, source_id, @mapping_input.merge("name" => "Second Wallet"))
      @item.activate!
      second
    end
end
