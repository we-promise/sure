require "test_helper"

class SecuritySplitRematerializeJobTest < ActiveJob::TestCase
  include EntriesTestHelper

  setup do
    @account = families(:empty).accounts.create!(name: "Brokerage", balance: 2000, cash_balance: 0, currency: "USD", accountable: Investment.new)
    @security = Security.create!(ticker: "SPLJ", name: "Split Job")
    @ex_date = 3.days.ago.to_date
    (@ex_date - 2..Date.current).each do |date|
      Security::Price.create!(security: @security, date: date, price: date < @ex_date ? 100 : 50, currency: "USD")
    end
    create_trade(@security, account: @account, qty: 10, price: 100, date: @ex_date - 2)
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    @security.splits.create!(ex_date: @ex_date, numerator: 2, denominator: 1, source: "manual")
  end

  test "the job rebuilds the security's holdings from the ex-date" do
    assert_equal [ 10, 10 ], quantities, "before the job the holdings still ignore the split"

    SecuritySplitRematerializeJob.perform_now(@account, @security)

    assert_equal [ 10, 20 ], quantities
  end

  # The job is a run scoped to the split security, so another security whose
  # rows stop before today is rebuilt through today with it.
  test "the job rebuilds another security behind today as a full sync would" do
    @security.splits.delete_all
    other = Security.create!(ticker: "OTHJ", name: "Other Job")
    (@ex_date - 2..Date.current + 2).each { |date| Security::Price.create!(security: other, date: date, price: 30 + date.day, currency: "USD") }
    create_trade(other, account: @account, qty: 6, price: 30, date: @ex_date - 1)
    Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances
    travel 1.day
    Security::Price.create!(security: @security, date: Date.current, price: 50, currency: "USD")
    @security.splits.create!(ex_date: @ex_date, numerator: 2, denominator: 1, source: "manual")
    assert_empty @account.holdings.where(security: other, date: Date.current), "precondition: the other's rows stop before today"

    SecuritySplitRematerializeJob.perform_now(@account.reload, @security)
    after_job = account_snapshot
    Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances

    assert_equal 20, @account.holdings.find_by!(security: @security, date: Date.current).qty, "precondition: the split applies"
    assert_equal account_snapshot, after_job
  end

  test "an account mid-sync is retried, not materialised, until its sync finishes" do
    sync = @account.syncs.create!
    sync.update_columns(status: "syncing")

    freeze_time do
      assert_enqueued_with(job: SecuritySplitRematerializeJob, args: [ @account, @security ]) do
        SecuritySplitRematerializeJob.perform_now(@account, @security)
      end
      assert_retried_in_30_seconds
    end
    assert_equal [ 10, 10 ], quantities

    sync.update_columns(status: "completed")
    SecuritySplitRematerializeJob.perform_now(@account, @security)

    assert_equal [ 10, 20 ], quantities
  end

  # retry_on's block runs only once the attempts are spent, so a retry while the
  # sync is still running defers again rather than materialising mid-sync.
  # retry_on counts attempts per exception, in exception_executions.
  test "a retry while the sync is still running defers again, and so does the last attempt" do
    @account.syncs.create!.update_columns(status: "syncing")

    retry_job = SecuritySplitRematerializeJob.new(@account, @security)
    retry_job.exception_executions = { "[SecuritySplitRematerializeJob::SyncInProgress]" => 5 }
    freeze_time do
      assert_enqueued_with(job: SecuritySplitRematerializeJob, args: [ @account, @security ]) { retry_job.perform_now }
      assert_retried_in_30_seconds
    end
    assert_equal [ 10, 10 ], quantities, "attempt 6 of 20 must not materialise while the sync runs"

    second_last_job = SecuritySplitRematerializeJob.new(@account, @security)
    second_last_job.exception_executions = { "[SecuritySplitRematerializeJob::SyncInProgress]" => 18 }
    freeze_time do
      assert_enqueued_with(job: SecuritySplitRematerializeJob, args: [ @account, @security ]) { second_last_job.perform_now }
      assert_retried_in_30_seconds
    end

    last_job = SecuritySplitRematerializeJob.new(@account, @security)
    last_job.exception_executions = { "[SecuritySplitRematerializeJob::SyncInProgress]" => 19 }
    freeze_time do
      assert_enqueued_with(job: SecuritySplitRematerializeJob, args: [ @account, @security ], at: 5.minutes.from_now) { last_job.perform_now }
    end
    assert_equal [ 10, 10 ], quantities, "with the attempts spent the job starts again rather than materialise mid-sync"
  end

  # A sync can run past Sync::VISIBLE_FOR, and one still running would
  # overwrite holdings rebuilt underneath it.
  test "a sync started seven minutes ago and still running holds the job back" do
    @account.syncs.create!.update_columns(status: "syncing", created_at: 7.minutes.ago)

    assert_enqueued_with(job: SecuritySplitRematerializeJob) do
      SecuritySplitRematerializeJob.perform_now(@account, @security)
    end
    assert_equal [ 10, 10 ], quantities
  end

  # A cancel request does not stop a sync that has started: it finishes its
  # work, and would overwrite holdings rebuilt underneath it.
  test "a running sync asked to cancel still holds the job back" do
    @account.syncs.create!.update_columns(status: "syncing", cancel_requested_at: Time.current)

    assert_enqueued_with(job: SecuritySplitRematerializeJob) do
      SecuritySplitRematerializeJob.perform_now(@account, @security)
    end
    assert_equal [ 10, 10 ], quantities
  end

  # A split is a fact about the security, so the write that enqueues these
  # runs in whichever family's zone made it. Each account's holdings are
  # dated by its own family's "today".
  test "the job materialises in the account's family time zone, not the enqueuer's" do
    @account.family.update!(timezone: "Pacific/Auckland")
    zones = []
    Balance::Materializer.any_instance.stubs(:materialize_balances).with { zones << Time.zone.name }

    Time.use_zone("UTC") { SecuritySplitRematerializeJob.perform_now(@account, @security) }

    assert_equal [ "Pacific/Auckland" ], zones
  end

  # Not UTC: the app's default zone is UTC, so a lost fallback would pass there.
  test "an unknown family zone falls back to the enqueuer's" do
    @account.family.update_column(:timezone, "Mars/Olympus_Mons")
    zones = []
    Balance::Materializer.any_instance.stubs(:materialize_balances).with { zones << Time.zone.name }

    Time.use_zone("Asia/Tokyo") { SecuritySplitRematerializeJob.perform_now(@account, @security) }

    assert_equal [ "Asia/Tokyo" ], zones
  end

  test "a pending sync does not hold the job back" do
    @account.syncs.create!

    assert_no_enqueued_jobs(only: SecuritySplitRematerializeJob) do
      SecuritySplitRematerializeJob.perform_now(@account, @security)
    end
    assert_equal [ 10, 20 ], quantities
  end

  # A normal sync puts IBKR's reported equity-summary totals over the
  # materializer's balances (Account::Syncer); a rebuild after a split must too.
  test "restores IBKR equity-summary balances after rematerializing" do
    ibkr_account = @account.family.ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
      .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "USD", current_balance: 2000, cash_balance: 0,
                             raw_equity_summary_payload: [ { report_date: @ex_date.iso8601, total: "1234.56" } ])
    ibkr_account.ensure_account_provider!(@account)
    assert_not_equal BigDecimal("1234.56"), balance_on(@ex_date), "before the job the balance is the materializer's"

    SecuritySplitRematerializeJob.perform_now(@account.reload, @security)

    assert_equal BigDecimal("1234.56"), balance_on(@ex_date)
  end

  # The job reaches the IBKR sync only through the syncer's provider check.
  test "a rebuild of an account not linked to IBKR never builds the IBKR balance sync" do
    IbkrAccount::HistoricalBalancesSync.expects(:new).never

    SecuritySplitRematerializeJob.perform_now(@account, @security)

    assert_equal [ 10, 20 ], quantities
  end

  private
    def balance_on(date)
      @account.balances.find_by!(date: date, currency: "USD").end_balance
    end

    # retry_on adds up to 15% jitter to the 30-second wait.
    def assert_retried_in_30_seconds
      delay = enqueued_jobs.last[:at] - Time.current.to_f
      assert_in_delta 32.25, delay, 2.25, "expected a retry 30 to 34.5 seconds out, got #{delay.round(2)}"
    end

    # The account's holdings, balances and lots, for comparing two runs.
    def account_snapshot
      {
        holdings: @account.holdings.order(:security_id, :date, :currency)
          .pluck(:security_id, :date, :currency, :qty, :price, :amount, :cost_basis),
        balances: @account.balances.order(:date, :currency)
          .pluck(:date, :currency, :balance, :cash_balance, :end_balance, :end_cash_balance),
        lots: @account.holding_lots.order(:security_id, :source_entry_id)
          .pluck(:security_id, :source_entry_id, :acquired_on, :qty, :unit_cost, :currency, :clamped)
      }
    end

    # The share count the day before the ex-date and on it.
    def quantities
      [ @ex_date - 1, @ex_date ].map { |date| @account.holdings.find_by!(security: @security, date: date).qty.to_i }
    end
end
