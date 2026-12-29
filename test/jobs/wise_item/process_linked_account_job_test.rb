# frozen_string_literal: true

require "test_helper"

class WiseItem::ProcessLinkedAccountJobTest < ActiveJob::TestCase
  setup do
    @family = families(:empty)
    @wise_item = WiseItem.create!(family: @family, name: "Test Wise", token: "test_token", profile_id: "123", profile_type: :personal)
    @eur = link_balance("EUR", "10000001")
    @gbp = link_balance("GBP", "10000003")

    conversion = {
      "id" => "interbalance_activity_9000000106",
      "type" => "INTERBALANCE",
      "resource" => { "type" => "BALANCE_TRANSACTION", "id" => "9000000106" },
      "title" => "To <strong>EUR</strong>",
      "primaryAmount" => "1,234.56 EUR",
      "secondaryAmount" => "1,000 GBP",
      "status" => "COMPLETED",
      "createdOn" => "2026-06-23T17:28:46.305Z"
    }
    [ @eur, @gbp ].each { |wise_account| wise_account.update!(raw_transactions_payload: [ conversion ]) }

    # The connection's sync booked Wise EUR; Wise GBP was linked after that
    # sync had picked the accounts it processes.
    WiseAccount::Processor.new(@eur).process
    @inflow = @eur.current_account.entries.find_by!(external_id: "wise_interbalance_9000000106_inflow")
  end

  test "books the balance, links its conversions and recalculates the account" do
    assert_difference -> { @gbp.current_account.syncs.count }, 1 do
      WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
    end

    outflow = @gbp.current_account.entries.find_by!(external_id: "wise_interbalance_9000000106_outflow")
    transfer = Transfer.find_by!(inflow_transaction_id: @inflow.entryable_id)
    assert_equal outflow.entryable_id, transfer.outflow_transaction_id
    assert transfer.confirmed?
    assert_equal %w[funds_movement funds_movement], [ @inflow, outflow ].map { |entry| entry.entryable.reload.kind }
    assert_empty @wise_item.syncs, "the connection's own sync is left alone"
  end

  test "gives the booked card refunds of this balance only the category of their purchase" do
    WiseItem.any_instance.expects(:categorize_card_refunds!).with(accounts: [ @gbp.current_account ]).once

    WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
  end

  test "leaves the card refunds alone when a row of the balance failed to book" do
    WiseAccount::Processor.any_instance.stubs(:process).returns(success: false, failed: 1)
    WiseItem.any_instance.expects(:categorize_card_refunds!).never

    WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
  end

  # The balance's processing lock keeps the job from interleaving with the
  # connection's sync processing the same balance.
  test "books nothing outside the balance's processing lock" do
    WiseAccount.any_instance.expects(:with_processing_lock).once # never yields

    WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)

    assert_empty @gbp.current_account.entries.where(source: "wise")
    assert_not Transfer.exists?(inflow_transaction_id: @inflow.entryable_id)
  end

  # The job books what a sync stored without knowing whether that sync's
  # import was complete, so it never counts as one (import_complete: false):
  # an entry no stored row books and the opening balance made with the account
  # stay, although the history is covered from before the balance opened.
  test "deletes no entry and leaves the opening balance where it is" do
    @wise_item.update!(import_all_history: true)
    @wise_item.merge_sync_metadata!("coverage" => %w[transfers activities].index_with {
      { "from" => "2020-01-01T00:00:00Z", "through" => Time.current.utc.iso8601, "version" => WiseItem::COVERAGE_VERSION }
    })
    @gbp.update!(raw_payload: @gbp.raw_payload.merge("creationTime" => "2026-04-01T10:00:00Z"))
    account = @gbp.current_account
    # As made with the account: its balance, two years back.
    Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 1250)
    stale = account.entries.create!(external_id: "wise_transfer_999", source: "wise", amount: 10, currency: "GBP",
                                    date: Date.new(2026, 9, 9), name: "Old payout", entryable: Transaction.new)

    WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)

    assert account.entries.exists?(external_id: "wise_interbalance_9000000106_outflow")
    assert Entry.exists?(stale.id), "the job deleted an entry no stored row books"
    anchor = account.valuations.opening_anchor.sole.entry.reload
    assert_equal [ 2.years.ago.to_date, BigDecimal("1250") ], [ anchor.date, anchor.amount ]
  end

  # The job can run before the connection's sync stores this build's
  # payloads, on what an older build stored: every conversion and jar move of
  # the profile on every balance. None of them books on a balance they never
  # touched.
  test "books no conversion or jar move of other currencies an older build stored on the balance" do
    usd = link_balance("USD", "10000004")
    old_build_rows = [
      { "id" => "interbalance_activity_77", "type" => "INTERBALANCE", "resource" => { "type" => "BALANCE_TRANSACTION", "id" => "77" },
        "title" => "To <strong>GBP</strong>", "primaryAmount" => "860 GBP", "secondaryAmount" => "1,000 EUR", "status" => "COMPLETED",
        "createdOn" => "2024-05-02T10:00:00.000Z" },
      { "id" => "interbalance_activity_78", "type" => "INTERBALANCE", "resource" => { "type" => "BALANCE_TRANSACTION", "id" => "78" },
        "title" => "To <strong>Holiday</strong>", "primaryAmount" => "200 EUR", "status" => "COMPLETED", "createdOn" => "2024-06-02T10:00:00.000Z" }
    ]
    usd.update!(raw_transactions_payload: old_build_rows)

    WiseItem::ProcessLinkedAccountJob.perform_now(usd)

    assert_empty usd.current_account.entries.where(source: "wise")
  end

  # Quietly: without linking or a log entry.
  test "does nothing for a balance unlinked before the job ran" do
    account = @gbp.current_account
    @gbp.account_provider.destroy!
    WiseItem.any_instance.expects(:link_jar_transfers!).never

    assert_no_difference "DebugLogEntry.count" do
      WiseItem::ProcessLinkedAccountJob.perform_now(@gbp.reload)
    end

    assert_empty account.entries.where(source: "wise")
    assert_empty account.syncs
  end

  test "does nothing while the connection is being deleted" do
    @wise_item.update_column(:scheduled_for_deletion, true)

    WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)

    assert_empty @gbp.current_account.entries.where(source: "wise")
    assert_empty @gbp.current_account.syncs
  end

  # The processor commits its rows one by one, so a raise after booking leaves
  # entries that only an account sync materialises into balances. As in the
  # connection's sync, the connection's conversions and Jar moves are linked
  # before that sync's transfer matching sees them.
  test "links and recalculates the account when processing fails after booking its transactions" do
    # The processor loads its own Account, so the stub covers every instance.
    Account.any_instance.stubs(:update!).raises(ActiveRecord::StatementInvalid, "statement timeout")

    assert_difference "DebugLogEntry.count", 1 do
      assert_difference -> { @gbp.current_account.syncs.count }, 1 do
        assert_difference -> { Transfer.where(inflow_transaction_id: @inflow.entryable_id).count }, 1 do
          WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
        end
      end
    end

    outflow = @gbp.current_account.entries.find_by!(external_id: "wise_interbalance_9000000106_outflow")
    transfer = Transfer.find_by!(inflow_transaction_id: @inflow.entryable_id)
    assert_equal outflow.entryable_id, transfer.outflow_transaction_id
    assert transfer.confirmed?
    assert_equal "processing", DebugLogEntry.order(:created_at).last.metadata["stage"]
  end

  test "does not recalculate the account when processing and then linking fail" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")
    WiseItem.any_instance.stubs(:link_jar_transfers!).raises(StandardError, "bang")

    assert_difference "DebugLogEntry.count", 2 do
      assert_no_difference -> { @gbp.current_account.syncs.count } do
        WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
      end
    end
    stages = DebugLogEntry.where(source: WiseItem::ProcessLinkedAccountJob.name).map { |log| log.metadata["stage"] }
    assert_equal %w[linking processing], stages.sort
  end

  # The account sync's transfer matching must only see linked legs, so the
  # recalculation waits for the linker even after a processing failure.
  test "leaves the card refunds alone after a processing failure" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")
    WiseItem.any_instance.expects(:categorize_card_refunds!).never

    assert_difference -> { @gbp.current_account.syncs.count }, 1 do
      WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
    end
  end

  test "logs a refund failure as such and does not recalculate the account" do
    WiseItem.any_instance.stubs(:categorize_card_refunds!).raises(StandardError, "boom")

    assert_no_difference -> { @gbp.current_account.syncs.count } do
      WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
    end

    assert_equal "refunds", DebugLogEntry.order(:created_at).last.metadata["stage"]
  end

  test "links before it recalculates after a processing failure" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")
    order = sequence("link, then recalculate")
    WiseItem.any_instance.expects(:link_jar_transfers!).once.in_sequence(order)
    Account.any_instance.expects(:sync_later).once.in_sequence(order)

    WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
  end

  test "retries a deadlock linking the connection's transfers" do
    WiseItem.any_instance.stubs(:link_jar_transfers!).raises(ActiveRecord::Deadlocked)

    assert_no_difference [ "DebugLogEntry.count", -> { @gbp.current_account.syncs.count } ] do
      assert_enqueued_with(job: WiseItem::ProcessLinkedAccountJob, args: [ @gbp ]) do
        WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
      end
    end
  end

  test "retries a deadlock linking the connection's transfers after a processing failure" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")
    WiseItem.any_instance.stubs(:link_jar_transfers!).raises(ActiveRecord::Deadlocked)

    assert_difference "DebugLogEntry.count", 1 do
      assert_no_difference -> { @gbp.current_account.syncs.count } do
        assert_enqueued_with(job: WiseItem::ProcessLinkedAccountJob, args: [ @gbp ]) do
          WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
        end
      end
    end
    assert_equal %w[processing], DebugLogEntry.where(source: WiseItem::ProcessLinkedAccountJob.name).map { |log| log.metadata["stage"] }
  end

  # Through the linker itself: a deadlock linking one pair is retried with
  # the job, and the account is not recalculated over the unlinked pair.
  test "retries a deadlock in the linker without recalculating the account" do
    Transfer.any_instance.stubs(:confirm!).raises(ActiveRecord::Deadlocked)

    assert_no_difference [ "DebugLogEntry.count", "Transfer.count", -> { @gbp.current_account.syncs.count } ] do
      assert_enqueued_with(job: WiseItem::ProcessLinkedAccountJob, args: [ @gbp ]) do
        WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
      end
    end
  end

  # The account sync's transfer matching must not see legs the linker has
  # not linked, so a linking failure leaves them for the next connection sync,
  # which links before it recalculates.
  test "does not recalculate the account when jar linking fails" do
    WiseItem.any_instance.stubs(:link_jar_transfers!).raises(StandardError, "boom")

    assert_difference "DebugLogEntry.count", 1 do
      assert_no_difference -> { @gbp.current_account.syncs.count } do
        WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
      end
    end
    assert_equal "linking", DebugLogEntry.order(:created_at).last.metadata["stage"]
  end

  test "a sync_later failure after a processing failure is logged for support, not raised" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")
    Account.any_instance.stubs(:sync_later).raises(ActiveRecord::StatementInvalid, "lock timeout")

    assert_difference "DebugLogEntry.count", 2 do
      assert_nothing_raised { WiseItem::ProcessLinkedAccountJob.perform_now(@gbp) }
    end

    scheduling, processing = DebugLogEntry.where(source: WiseItem::ProcessLinkedAccountJob.name)
                                          .partition { |log| log.message.match?(/schedule/) }
    assert_equal [ 1, 1 ], [ scheduling.size, processing.size ]
    log = scheduling.first
    assert_equal [ "wise", @gbp.account_provider, "ActiveRecord::StatementInvalid" ],
      [ log.provider_key, log.account_provider, log.metadata["error_class"] ]
    assert_equal "processing", processing.first.metadata["stage"]
  end

  # Processing and linking succeeded, so the failure is the recalculation's
  # alone: it is logged as such, once, and not as a failed process.
  test "a sync_later failure after success is logged once as a scheduling failure" do
    Account.any_instance.expects(:sync_later).once.raises(ActiveRecord::StatementInvalid, "lock timeout")

    assert_difference "DebugLogEntry.count", 1 do
      assert_nothing_raised { WiseItem::ProcessLinkedAccountJob.perform_now(@gbp) }
    end

    assert_match(/schedule/, DebugLogEntry.order(:created_at).last.message)
    assert Transfer.find_by!(inflow_transaction_id: @inflow.entryable_id).confirmed?
  end

  test "a failure before the account is read is logged, not raised" do
    WiseAccount.any_instance.stubs(:current_account).raises(ActiveRecord::ConnectionNotEstablished, "gone")

    assert_difference "DebugLogEntry.count", 1 do
      assert_nothing_raised { WiseItem::ProcessLinkedAccountJob.perform_now(@gbp) }
    end
    assert_equal "loading", DebugLogEntry.order(:created_at).last.metadata["stage"]
  end

  # The next sync processes the balance anyway, so a failure is logged for
  # support rather than retried for weeks.
  test "logs a processing failure for support instead of raising" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")

    assert_difference "DebugLogEntry.count", 1 do
      WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
    end

    log = DebugLogEntry.order(:created_at).last
    assert_equal "provider_sync_error", log.category
    assert_equal "wise", log.provider_key
    assert_equal @gbp.account_provider, log.account_provider
    assert_equal "StandardError", log.metadata["error_class"]
    assert_equal "processing", log.metadata["stage"]
    assert_equal 1, @gbp.current_account.syncs.count, "recalculated, as on success"
  end

  test "retries a deadlock with the connection's sync" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(ActiveRecord::Deadlocked)

    assert_no_difference [ "DebugLogEntry.count", -> { @gbp.current_account.syncs.count } ] do
      assert_enqueued_with(job: WiseItem::ProcessLinkedAccountJob, args: [ @gbp ]) do
        WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
      end
    end
  end

  test "retries a deadlock scheduling the recalculation" do
    Account.any_instance.expects(:sync_later).once.raises(ActiveRecord::Deadlocked)

    assert_no_difference "DebugLogEntry.count" do
      assert_enqueued_with(job: WiseItem::ProcessLinkedAccountJob, args: [ @gbp ]) do
        WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
      end
    end
  end

  test "retries a deadlock scheduling the recalculation after a processing failure" do
    WiseAccount::Processor.any_instance.stubs(:process).raises(StandardError, "boom")
    Account.any_instance.expects(:sync_later).once.raises(ActiveRecord::Deadlocked)

    assert_enqueued_with(job: WiseItem::ProcessLinkedAccountJob, args: [ @gbp ]) do
      WiseItem::ProcessLinkedAccountJob.perform_now(@gbp)
    end
  end

  private

    def link_balance(currency, balance_id)
      wise_account = WiseAccount.create!(wise_item: @wise_item, balance_id: balance_id, name: "Wise #{currency}",
                                         currency: currency, current_balance: 0, raw_payload: { "type" => "STANDARD" })
      AccountProvider.create!(
        account: Account.create!(family: @family, name: "Wise #{currency}", accountable: Depository.new(subtype: "checking"),
                                 balance: 0, currency: currency),
        provider: wise_account
      )
      wise_account
    end
end
