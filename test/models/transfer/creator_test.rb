require "test_helper"

class Transfer::CreatorTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include GoalPledgeTestHelper

  setup do
    @family = families(:dylan_family)
    @source_account = accounts(:depository)
    @destination_account = accounts(:investment)
    @date = Date.current
    @amount = 100
    # Ensure the Investment Contributions category exists for transfer tests
    @investment_category = ensure_investment_contributions_category(@family)
  end

  test "creates investment contribution when transferring from depository to investment" do
    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: @destination_account.id,
      date: @date,
      amount: @amount
    )

    transfer = creator.create

    assert transfer.persisted?
    assert_equal "confirmed", transfer.status

    # Verify outflow transaction is marked as investment_contribution
    outflow = transfer.outflow_transaction
    assert_equal "investment_contribution", outflow.kind
    assert outflow.transfer?, "investment_contribution should be recognized as a transfer"
    assert_equal @amount, outflow.entry.amount
    assert_equal @source_account.currency, outflow.entry.currency
    assert_equal "Transfer to #{@destination_account.name}", outflow.entry.name
    assert_equal @investment_category, outflow.category, "Should auto-assign Investment Contributions category"

    # Verify inflow transaction (always funds_movement)
    inflow = transfer.inflow_transaction
    assert_equal "funds_movement", inflow.kind
    assert inflow.transfer?, "funds_movement should be recognized as a transfer"
    assert_equal(@amount * -1, inflow.entry.amount)
    assert_equal @destination_account.currency, inflow.entry.currency
    assert_equal "Transfer from #{@source_account.name}", inflow.entry.name
  end

  test "creates basic transfer between depository accounts" do
    other_depository = @family.accounts.create!(name: "Savings", balance: 1000, currency: "USD", accountable: Depository.new)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: other_depository.id,
      date: @date,
      amount: @amount
    )

    transfer = creator.create

    assert transfer.persisted?
    assert_equal "confirmed", transfer.status
    assert transfer.regular_transfer?
    assert_equal "transfer", transfer.transfer_type

    # Verify outflow transaction (depository to depository = funds_movement)
    outflow = transfer.outflow_transaction
    assert_equal "funds_movement", outflow.kind
    assert_nil outflow.category, "Should NOT auto-assign category for regular transfers"

    # Verify inflow transaction
    inflow = transfer.inflow_transaction
    assert_equal "funds_movement", inflow.kind
  end

  test "creates investment contribution when transferring from depository to crypto" do
    crypto_account = accounts(:crypto)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: crypto_account.id,
      date: @date,
      amount: @amount
    )

    transfer = creator.create

    assert transfer.persisted?

    # Verify outflow transaction is investment_contribution (not funds_movement)
    outflow = transfer.outflow_transaction
    assert_equal "investment_contribution", outflow.kind
    assert_equal "Transfer to #{crypto_account.name}", outflow.entry.name
    assert_equal @investment_category, outflow.category

    # Verify inflow transaction with currency handling
    inflow = transfer.inflow_transaction
    assert_equal "funds_movement", inflow.kind
    assert_equal "Transfer from #{@source_account.name}", inflow.entry.name
    assert_equal crypto_account.currency, inflow.entry.currency
  end

  test "creates funds_movement for investment to investment transfer (rollover)" do
    # Rollover case: investment → investment should stay as funds_movement
    other_investment = @family.accounts.create!(name: "IRA", balance: 5000, currency: "USD", accountable: Investment.new)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @destination_account.id, # investment account
      destination_account_id: other_investment.id,
      date: @date,
      amount: @amount
    )

    transfer = creator.create

    assert transfer.persisted?

    # Verify outflow is funds_movement (NOT investment_contribution for rollovers)
    outflow = transfer.outflow_transaction
    assert_equal "funds_movement", outflow.kind
    assert_nil outflow.category, "Should NOT auto-assign category for investment→investment transfers"

    # Verify inflow
    inflow = transfer.inflow_transaction
    assert_equal "funds_movement", inflow.kind
  end

  test "creates loan payment" do
    loan_account = accounts(:loan)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: loan_account.id,
      date: @date,
      amount: @amount
    )

    transfer = creator.create

    assert transfer.persisted?
    assert transfer.loan_payment?
    assert_equal "loan_payment", transfer.transfer_type

    # Verify outflow transaction is marked as loan payment
    outflow = transfer.outflow_transaction
    assert_equal "loan_payment", outflow.kind
    assert_equal "Payment to #{loan_account.name}", outflow.entry.name

    # Verify inflow transaction
    inflow = transfer.inflow_transaction
    assert_equal "funds_movement", inflow.kind
    assert_equal "Payment from #{@source_account.name}", inflow.entry.name
  end

  test "creates credit card payment" do
    credit_card_account = accounts(:credit_card)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: credit_card_account.id,
      date: @date,
      amount: @amount
    )

    transfer = creator.create

    assert transfer.persisted?
    assert transfer.liability_payment?
    assert_equal "liability_payment", transfer.transfer_type

    # Verify outflow transaction is marked as payment for liability
    outflow = transfer.outflow_transaction
    assert_equal "cc_payment", outflow.kind
    assert_equal "Payment to #{credit_card_account.name}", outflow.entry.name

    # Verify inflow transaction
    inflow = transfer.inflow_transaction
    assert_equal "funds_movement", inflow.kind
    assert_equal "Payment from #{@source_account.name}", inflow.entry.name
  end

  test "raises error when source account ID is invalid" do
    assert_raises(ActiveRecord::RecordNotFound) do
      Transfer::Creator.new(
        family: @family,
        source_account_id: 99999,
        destination_account_id: @destination_account.id,
        date: @date,
        amount: @amount
      )
    end
  end

  test "raises error when destination account ID is invalid" do
    assert_raises(ActiveRecord::RecordNotFound) do
      Transfer::Creator.new(
        family: @family,
        source_account_id: @source_account.id,
        destination_account_id: 99999,
        date: @date,
        amount: @amount
      )
    end
  end

  test "raises error when source account belongs to different family" do
    other_family = families(:empty)

    assert_raises(ActiveRecord::RecordNotFound) do
      Transfer::Creator.new(
        family: other_family,
        source_account_id: @source_account.id,
        destination_account_id: @destination_account.id,
        date: @date,
        amount: @amount
      )
    end
  end

  test "creates transfer with custom exchange rate when provided" do
    # Create accounts with different currencies
    usd_account = @family.accounts.create!(name: "USD Account", balance: 1000, currency: "USD", accountable: Depository.new)
    eur_account = @family.accounts.create!(name: "EUR Account", balance: 1000, currency: "EUR", accountable: Depository.new)

    custom_rate = 0.92 # 1 USD = 0.92 EUR
    amount = 100

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: usd_account.id,
      destination_account_id: eur_account.id,
      date: @date,
      amount: amount,
      exchange_rate: custom_rate
    )

    transfer = creator.create

    assert transfer.persisted?

    # Verify outflow transaction is in source currency
    outflow = transfer.outflow_transaction
    assert_equal amount, outflow.entry.amount
    assert_equal "USD", outflow.entry.currency

    # Verify inflow transaction uses custom exchange rate
    inflow = transfer.inflow_transaction
    expected_eur_amount = (amount * custom_rate * -1).round(2)
    assert_in_delta expected_eur_amount, inflow.entry.amount, 0.01
    assert_equal "EUR", inflow.entry.currency
  end

  test "falls back to fetched exchange rate when custom rate not provided" do
    # Create accounts with different currencies
    usd_account = @family.accounts.create!(name: "USD Account", balance: 1000, currency: "USD", accountable: Depository.new)
    gbp_account = @family.accounts.create!(name: "GBP Account", balance: 1000, currency: "GBP", accountable: Depository.new)

    # Mock the exchange rate lookup
    ExchangeRate.expects(:find_or_fetch_rate)
                .with(from: "USD", to: "GBP", date: @date)
                .returns(OpenStruct.new(rate: 0.79))

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: usd_account.id,
      destination_account_id: gbp_account.id,
      date: @date,
      amount: 100
    )

    transfer = creator.create

    assert transfer.persisted?
    assert_equal "USD", transfer.outflow_transaction.entry.currency
    assert_equal "GBP", transfer.inflow_transaction.entry.currency
  end

  test "raises when no exchange rate available and none provided" do
    # Create accounts with different currencies
    usd_account = @family.accounts.create!(name: "USD Account", balance: 1000, currency: "USD", accountable: Depository.new)
    jpy_account = @family.accounts.create!(name: "JPY Account", balance: 100000, currency: "JPY", accountable: Depository.new)

    # Mock no exchange rate found
    ExchangeRate.expects(:find_or_fetch_rate)
                .with(from: "USD", to: "JPY", date: @date)
                .returns(nil)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: usd_account.id,
      destination_account_id: jpy_account.id,
      date: @date,
      amount: 100
    )

    assert_raises(Money::ConversionError) do
      creator.create
    end
  end

  test "custom exchange rate with very small value is valid" do
    usd_account = @family.accounts.create!(name: "USD Account", balance: 1000, currency: "USD", accountable: Depository.new)
    eur_account = @family.accounts.create!(name: "EUR Account", balance: 1000, currency: "EUR", accountable: Depository.new)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: usd_account.id,
      destination_account_id: eur_account.id,
      date: @date,
      amount: 100,
      exchange_rate: 0.000001
    )

    transfer = creator.create

    assert transfer.persisted?
    assert_in_delta(-0.0001, transfer.inflow_transaction.entry.amount, 0.0001)
  end

  test "schedules entry scheduled sync jobs for future-dated transfers" do
    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: @destination_account.id,
      date: 3.days.from_now.to_date,
      amount: @amount
    )

    transfer = nil
    assert_enqueued_jobs 2, only: EntryScheduledSyncJob do
      transfer = creator.create
    end

    enqueued_ids = enqueued_jobs.select { |j| j["job_class"] == "EntryScheduledSyncJob" }.flat_map { |j| j["arguments"] }
    assert_includes enqueued_ids, transfer.inflow_transaction.entry.id
    assert_includes enqueued_ids, transfer.outflow_transaction.entry.id
  end

  test "syncs both accounts for a same-day (non-scheduled) transfer" do
    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: @destination_account.id,
      date: Date.current,
      amount: @amount
    )

    Account.any_instance.expects(:sync_later).at_least(2)

    creator.create
  end

  test "creates transfer with tags applied to both transactions" do
    other_depository = @family.accounts.create!(name: "Savings", balance: 1000, currency: "USD", accountable: Depository.new)
    tag = tags(:one)

    creator = Transfer::Creator.new(
      family: @family,
      source_account_id: @source_account.id,
      destination_account_id: other_depository.id,
      date: @date,
      amount: @amount,
      tag_ids: [ tag.id ]
    )

    transfer = creator.create

    assert_equal [ tag.id ], transfer.outflow_transaction.tag_ids
    assert_equal [ tag.id ], transfer.inflow_transaction.tag_ids
  end

  # we-promise/sure#4226: a transfer pledge resolved only from provider
  # imports, so a deposit booked in the app never matched it.
  test "a transfer into an account with an open transfer pledge resolves it" do
    pledge = goal_pledges(:open_transfer)
    source = @family.accounts.create!(name: "Savings source", balance: 1000, currency: "USD", accountable: Depository.new)

    transfer = Transfer::Creator.new(
      family: @family, source_account_id: source.id, destination_account_id: pledge.account_id,
      date: Date.current, amount: 200
    ).create

    pledge.reload
    assert_equal "matched", pledge.status
    assert_equal transfer.inflow_transaction.id, pledge.matched_transaction_id
    assert_equal pledge.id, transfer.inflow_transaction.reload.extra.dig("goal", "pledge_id")
  end

  test "a transfer into a goal-linked investment account resolves its pledge" do
    pledge = open_transfer_pledge(@destination_account, amount: 150)

    transfer = Transfer::Creator.new(
      family: @family, source_account_id: @source_account.id, destination_account_id: @destination_account.id,
      date: Date.current, amount: 150
    ).create

    assert_equal transfer.inflow_transaction.id, pledge.reload.matched_transaction_id
  end

  test "a transfer out of the pledged account does not resolve it" do
    pledge = goal_pledges(:open_transfer)

    transfer = Transfer::Creator.new(
      family: @family, source_account_id: pledge.account_id, destination_account_id: @destination_account.id,
      date: Date.current, amount: 200
    ).create

    assert_equal "open", pledge.reload.status
    assert_nil transfer.outflow_transaction.reload.extra.dig("goal", "pledge_id")
  end

  # The API wraps trade creation, and so this, in its own transaction. The
  # pledge must wait for that to commit: resolving it inside would let a
  # rescued database error in the reconciler abort the caller's transaction.
  test "pledge reconciliation waits for the caller's transaction to commit" do
    pledge = goal_pledges(:open_transfer)
    source = @family.accounts.create!(name: "Savings source", balance: 1000, currency: "USD", accountable: Depository.new)

    ApplicationRecord.transaction do
      Transfer::Creator.new(
        family: @family, source_account_id: source.id, destination_account_id: pledge.account_id,
        date: Date.current, amount: 200
      ).create

      assert_equal "open", pledge.reload.status
    end

    assert_equal "matched", pledge.reload.status
  end

  test "a rolled-back caller transaction leaves the pledge open" do
    pledge = goal_pledges(:open_transfer)
    source = @family.accounts.create!(name: "Savings source", balance: 1000, currency: "USD", accountable: Depository.new)

    ApplicationRecord.transaction do
      Transfer::Creator.new(
        family: @family, source_account_id: source.id, destination_account_id: pledge.account_id,
        date: Date.current, amount: 200
      ).create
      raise ActiveRecord::Rollback
    end

    assert_equal "open", pledge.reload.status
    assert_nil pledge.matched_transaction_id
  end

  test "a failure to schedule the account sync still reconciles the pledge of the saved transfer" do
    pledge = goal_pledges(:open_transfer)
    source = @family.accounts.create!(name: "Savings source", balance: 1000, currency: "USD", accountable: Depository.new)
    Transfer.any_instance.stubs(:sync_account_later).raises(StandardError, "queue is down")

    assert_difference "Transfer.count", 1 do
      assert_raises(StandardError) do
        Transfer::Creator.new(
          family: @family, source_account_id: source.id, destination_account_id: pledge.account_id,
          date: Date.current, amount: 200
        ).create
      end
    end

    assert_equal "matched", pledge.reload.status
  end

  # Jobs are enqueued after commit, so a queue outage there leaves the pending
  # Sync rows saved with no job behind them, and sync_later joins such a row
  # without enqueuing one.
  test "a retry queues a job for the syncs a failed enqueue left waiting" do
    source = @family.accounts.create!(name: "Savings source", balance: 1000, currency: "USD", accountable: Depository.new)
    attributes = {
      family: @family, source_account_id: source.id, destination_account_id: @destination_account.id,
      date: @date, amount: @amount, idempotency_key: SecureRandom.uuid
    }
    adapter = SyncJob.queue_adapter
    adapter.stubs(:enqueue).raises(StandardError, "queue is down")

    assert_difference "Transfer.count", 1 do
      assert_raises(StandardError) { Transfer::Creator.new(**attributes).create }
    end
    waiting = Sync.where(syncable: [ source, @destination_account ], status: "pending").to_a
    assert_not_empty waiting, "the sync row commits before its job is enqueued"

    adapter.unstub(:enqueue)
    clear_enqueued_jobs
    assert_no_difference "Transfer.count" do
      Transfer::Creator.new(**attributes).create
    end

    queued = enqueued_jobs.select { |job| job[:job] == SyncJob }.map { |job| GlobalID::Locator.locate(job[:args].first["_aj_globalid"]) }
    waiting.each { |sync| assert_includes queued, sync }
    assert_equal [ source, @destination_account ].sort_by(&:id), queued.map(&:syncable).uniq.sort_by(&:id)
  end

  test "a replay does not queue another job for a sync it is not waiting on" do
    attributes = { family: @family, source_account_id: @source_account.id, destination_account_id: @destination_account.id, date: @date, amount: @amount, idempotency_key: SecureRandom.uuid }
    Transfer::Creator.new(**attributes).create
    Sync.where(syncable: [ @source_account, @destination_account ]).update_all(status: "completed")
    clear_enqueued_jobs

    Transfer::Creator.new(**attributes).create

    assert_equal 2, enqueued_jobs.count { |job| job[:job] == SyncJob }, "one new sync per account, each queued once"
  end

  test "the same key from two source accounts makes two transfers into one destination" do
    key = SecureRandom.uuid
    other_source = @family.accounts.create!(name: "Second source", balance: 1000, currency: "USD", accountable: Depository.new)

    assert_difference "Transfer.count", 2 do
      [ @source_account, other_source ].each do |source|
        Transfer::Creator.new(
          family: @family, source_account_id: source.id, destination_account_id: @destination_account.id,
          date: @date, amount: @amount, destination_fee_amount: 1, idempotency_key: key
        ).create
      end
    end
  end

  test "a key reused for a different request is refused before the amount is converted" do
    usd_account = @family.accounts.create!(name: "USD Account", balance: 1000, currency: "USD", accountable: Depository.new)
    jpy_account = @family.accounts.create!(name: "JPY Account", balance: 100000, currency: "JPY", accountable: Depository.new)
    attributes = { family: @family, source_account_id: usd_account.id, destination_account_id: jpy_account.id, date: @date, idempotency_key: SecureRandom.uuid }
    Transfer::Creator.new(**attributes, amount: 100, exchange_rate: 150).create

    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    assert_raises(Transfer::Creator::StaleIdempotencyKeyError) do
      Transfer::Creator.new(**attributes, amount: 99).create
    end
  end

  test "a reconcile failure does not undo the transfer" do
    pledge = goal_pledges(:open_transfer)
    source = @family.accounts.create!(name: "Savings source", balance: 1000, currency: "USD", accountable: Depository.new)
    GoalPledge.any_instance.stubs(:resolve_with!).raises(StandardError, "boom")

    transfer = nil
    assert_difference "Transfer.count", 1 do
      transfer = Transfer::Creator.new(
        family: @family, source_account_id: source.id, destination_account_id: pledge.account_id,
        date: Date.current, amount: 200
      ).create
    end

    assert transfer.persisted?
    assert_equal "open", pledge.reload.status
  end

  test "an identical retry returns the same transfer when the converted amount has more than 4 decimals" do
    euro_account = @family.accounts.create!(name: "Euro", balance: 0, currency: "EUR", accountable: Depository.new)
    attributes = {
      family: @family, source_account_id: @source_account.id, destination_account_id: euro_account.id,
      date: @date, amount: 1, exchange_rate: "0.333333", idempotency_key: SecureRandom.uuid
    }

    first = Transfer::Creator.new(**attributes).create

    assert_no_difference "Transfer.count" do
      assert_equal first, Transfer::Creator.new(**attributes).create
    end
  end

  test "a retry that names no exchange_rate matches even after a newer rate was imported" do
    euro_account = @family.accounts.create!(name: "Euro", balance: 0, currency: "EUR", accountable: Depository.new)
    rate = ExchangeRate.create!(from_currency: @source_account.currency, to_currency: "EUR", date: @date, rate: 0.9)
    attributes = {
      family: @family, source_account_id: @source_account.id, destination_account_id: euro_account.id,
      date: @date, amount: @amount, idempotency_key: SecureRandom.uuid
    }

    first = Transfer::Creator.new(**attributes).create
    rate.update!(rate: 1.0)

    assert_no_difference "Transfer.count" do
      assert_equal first, Transfer::Creator.new(**attributes).create
    end
  end

  test "a retry that names a different exchange_rate is a stale key even after a newer rate was imported" do
    euro_account = @family.accounts.create!(name: "Euro", balance: 0, currency: "EUR", accountable: Depository.new)
    attributes = {
      family: @family, source_account_id: @source_account.id, destination_account_id: euro_account.id,
      date: @date, amount: @amount, idempotency_key: SecureRandom.uuid
    }

    Transfer::Creator.new(**attributes, exchange_rate: "0.9").create

    assert_raises(Transfer::Creator::StaleIdempotencyKeyError) do
      Transfer::Creator.new(**attributes, exchange_rate: "1.0").create
    end
  end

  test "a retry that names no exchange_rate replays a transfer made with an explicit one" do
    euro_account = @family.accounts.create!(name: "Euro", balance: 0, currency: "EUR", accountable: Depository.new)
    attributes = {
      family: @family, source_account_id: @source_account.id, destination_account_id: euro_account.id,
      date: @date, amount: @amount, idempotency_key: SecureRandom.uuid
    }

    first = Transfer::Creator.new(**attributes, exchange_rate: "0.9").create

    assert_no_difference "Transfer.count" do
      assert_equal first, Transfer::Creator.new(**attributes).create
    end
  end

  test "a retry with different tags is a stale key, not a replay" do
    other_depository = @family.accounts.create!(name: "Savings", balance: 1000, currency: "USD", accountable: Depository.new)
    attributes = {
      family: @family, source_account_id: @source_account.id, destination_account_id: other_depository.id,
      date: @date, amount: @amount, idempotency_key: SecureRandom.uuid
    }

    Transfer::Creator.new(**attributes, tag_ids: [ tags(:one).id ]).create

    assert_raises(Transfer::Creator::StaleIdempotencyKeyError) do
      Transfer::Creator.new(**attributes, tag_ids: [ tags(:two).id ]).create
    end
  end

  test "a retry still replays after a rule or the user added a tag" do
    other_depository = @family.accounts.create!(name: "Savings", balance: 1000, currency: "USD", accountable: Depository.new)
    attributes = {
      family: @family, source_account_id: @source_account.id, destination_account_id: other_depository.id,
      date: @date, amount: @amount, idempotency_key: SecureRandom.uuid, tag_ids: [ tags(:one).id ]
    }
    first = Transfer::Creator.new(**attributes).create
    first.outflow_transaction.update!(tag_ids: [ tags(:one).id, tags(:two).id ])

    assert_no_difference "Transfer.count" do
      assert_equal first, Transfer::Creator.new(**attributes).create
    end
  end

  test "a fee transfer that loses the race to create the fees category uses the winner's" do
    name = I18n.t("models.category.defaults.fees")
    @family.categories.where(name: name).destroy_all
    winner = @family.categories.create!(name: name)
    ActiveRecord::Associations::CollectionProxy.any_instance.stubs(:find_or_create_by!).with(name: name).raises(ActiveRecord::RecordNotUnique)

    transfer = Transfer::Creator.new(
      family: @family, source_account_id: @source_account.id, destination_account_id: @destination_account.id,
      date: @date, amount: @amount, source_fee_amount: 2, idempotency_key: SecureRandom.uuid
    ).create

    assert_equal winner, transfer.fee_transactions.sole.category
  end

  test "a keyed retry that leaves the date out matches the transfer made on an earlier day" do
    other_depository = @family.accounts.create!(name: "Savings", balance: 1000, currency: "USD", accountable: Depository.new)
    attributes = {
      family: @family, source_account_id: @source_account.id, destination_account_id: other_depository.id,
      amount: @amount, idempotency_key: SecureRandom.uuid
    }

    first = Transfer::Creator.new(**attributes, date: nil).create
    assert_equal Date.current, first.outflow_transaction.entry.date

    travel_to 1.day.from_now do
      assert_no_difference "Transfer.count" do
        assert_equal first, Transfer::Creator.new(**attributes, date: nil).create
      end

      # A date that was asked for must still agree with the stored one.
      assert_raises(Transfer::Creator::StaleIdempotencyKeyError) do
        Transfer::Creator.new(**attributes, date: Date.current).create
      end
    end
  end
end
