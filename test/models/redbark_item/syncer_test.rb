# frozen_string_literal: true

require "test_helper"

class RedbarkItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @redbark_item = redbark_items(:one)
    @redbark_account = redbark_accounts(:savings_account)
    @family = @redbark_item.family

    account = @family.accounts.create!(
      name: "Mortgage", balance: 400_000, currency: "AUD",
      accountable: Loan.new(rate_type: "variable", interest_rate: 6.25)
    )
    @redbark_account.ensure_account_provider!(account)

    @syncer = RedbarkItem::Syncer.new(@redbark_item)
  end

  # A sync reads the bank in one phase and acts on what it read in the next.
  # RedbarkAccount::LoanDetailsProcessor decides whether a stored snapshot
  # belongs to the sync now running by comparing the stamp the import wrote
  # against the date the processing was given. If those two come from separate
  # readings of the clock, a sync that fetches at 23:59 and processes at 00:00
  # discards the snapshot it has just stored, and the rate change in it is lost
  # until the bank happens to move the rate again.
  #
  # THE SYNC IS MADE TO CROSS MIDNIGHT, and that is the whole design of the
  # test. Comparing the two values alone proves nothing: two separate readings
  # of the clock return the same date on all but one run in 86,400, so a test
  # that merely compared them would pass against the very defect it names --
  # which is what the first version of this test did. The
  # clock is moved past midnight while the import is in flight, so a second
  # reading taken afterwards can only disagree with the first.
  test "the account details stamp and the processing date come from one clock" do
    stamped = nil
    dated = nil
    before_midnight = Time.zone.local(2026, 9, 21, 23, 59, 59)

    travel_to before_midnight do
      @redbark_item.expects(:import_latest_redbark_data).with { |**kwargs|
        stamped = kwargs[:fetched_at]
        # The fetch takes two seconds and the day turns while it runs.
        travel_to Time.zone.local(2026, 9, 22, 0, 0, 1)
        true
      }.returns({})

      @redbark_item.expects(:process_accounts).with { |**kwargs|
        dated = kwargs[:as_of]
        true
      }.returns([])

      @syncer.perform_sync(mock_sync)
    end

    assert_kind_of Date, dated, "the processing phase was not given a date at all"
    assert_not_nil stamped, "the import phase was not given a clock to stamp with"
    assert_equal Date.new(2026, 9, 21), stamped.to_date,
                 "the stamp was not taken before midnight, so the test is not exercising the crossing"
    assert_equal stamped.to_date, dated,
                 "the import stamped one date and the processing dated its findings by another"
  end

  # The stamp is the clock read when the sync starts, not a later reading:
  # here the day turns while the first status is written, before the import.
  test "the account details stamp is the clock read when the sync starts" do
    stamped = nil
    before_midnight = Time.zone.local(2026, 9, 21, 23, 59, 59)
    sync = mock_sync

    travel_to before_midnight do
      sync.stubs(:update!).with { |*|
        travel_to Time.zone.local(2026, 9, 22, 0, 0, 1)
        true
      }
      @redbark_item.expects(:import_latest_redbark_data).with { |**kwargs|
        stamped = kwargs[:fetched_at]
        true
      }.returns({})
      @redbark_item.stubs(:process_accounts).returns([])

      @syncer.perform_sync(sync)
    end

    assert_equal before_midnight, stamped
  end

  # The processing date is the family's, read from the same clock as the stamp.
  # 19:00 UTC on the 20th is the 21st in Sydney.
  test "the processing date is the family's date for the sync's clock" do
    @family.update!(timezone: "Australia/Sydney")
    dated = nil

    travel_to Time.utc(2026, 9, 20, 19, 0, 0) do
      @redbark_item.stubs(:import_latest_redbark_data).returns({})
      @redbark_item.expects(:process_accounts).with { |**kwargs|
        dated = kwargs[:as_of]
        true
      }.returns([])

      @syncer.perform_sync(mock_sync)
    end

    assert_equal Date.new(2026, 9, 21), dated
  end

  test "the syncer is the provider kit's syncer" do
    assert_operator RedbarkItem::Syncer, :<, ProviderItem::Syncer
  end

  # A skipped account is remembered as ignored; it must not keep the
  # connection flagged as awaiting setup or count as unlinked work.
  test "an account the user skipped is not awaiting setup" do
    @redbark_item.stubs(:import_latest_redbark_data).returns({})
    @redbark_item.stubs(:process_accounts).returns([])
    skipped = @redbark_item.redbark_accounts.create!(redbark_account_id: "rb_skipped", name: "Skipped", currency: "AUD", ignored: true)

    sync = Sync.create!(syncable: @redbark_item)
    @syncer.perform_sync(sync)

    assert_equal [ 2, 1, 0 ], sync.reload.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts")
    assert_not @redbark_item.reload.pending_account_setup?

    skipped.update!(ignored: false)
    @syncer.perform_sync(Sync.create!(syncable: @redbark_item))

    assert @redbark_item.reload.pending_account_setup?
  end

  # The importer reports per-account failures under "errors" in the stats it
  # returns; the sync surfaces each one rather than reporting a clean run.
  test "the import's own errors are the sync's errors" do
    errors = [ { message: "Transactions fetch failed", context: "transactions", timestamp: "2026-09-21T00:00:00Z" } ]
    @redbark_item.stubs(:import_latest_redbark_data).returns({ "errors" => errors })
    @redbark_item.stubs(:process_accounts).returns([])

    sync = Sync.create!(syncable: @redbark_item)
    @syncer.perform_sync(sync)

    assert_equal [ "Transactions fetch failed" ], sync.reload.sync_stats["errors"].map { |error| error["message"] }
    assert_equal 1, sync.sync_stats["total_errors"]
  end

  test "an import without errors is a clean run" do
    @redbark_item.stubs(:import_latest_redbark_data).returns({ "accounts_imported" => 1 })
    @redbark_item.stubs(:process_accounts).returns([])

    sync = Sync.create!(syncable: @redbark_item)
    @syncer.perform_sync(sync)

    assert_equal 0, sync.reload.sync_stats["total_errors"]
  end

  test "a rejected API key fails the sync as invalid credentials" do
    @redbark_item.stubs(:import_latest_redbark_data).raises(Provider::Redbark::AuthenticationError.new("bad key", :unauthorized))
    Sentry.stubs(:capture_exception)

    error = assert_raises(ProviderItem::Syncer::SafeSyncError) { @syncer.perform_sync(Sync.create!(syncable: @redbark_item)) }

    assert_equal I18n.t("redbark_items.syncer.credentials_invalid"), error.message

    @redbark_item.stubs(:import_latest_redbark_data).raises(StandardError, "boom")
    other = assert_raises(ProviderItem::Syncer::SafeSyncError) { @syncer.perform_sync(Sync.create!(syncable: @redbark_item)) }
    assert_equal I18n.t("redbark_items.syncer.failed"), other.message
  end

  # Every locale that translated the old sync status messages keeps them
  # under the kit's syncer keys rather than falling back to English.
  test "translated sync status messages carry over to the syncer keys" do
    keys = %w[importing_accounts processing_transactions calculating_balances checking_account_configuration accounts_need_setup]
    locales = Dir[Rails.root.join("config/locales/views/redbark_items/*.yml")].map { |path| File.basename(path, ".yml").to_sym } - [ :en ]
    assert_operator locales.size, :>=, 14

    expected = { de: "Konten werden aus Redbark importiert …", nb: "Importerer kontoer fra Redbark..." }
    expected.each { |locale, text| assert_equal text, I18n.t("redbark_items.syncer.importing_accounts", locale: locale, fallback: false) }

    locales.each do |locale|
      missing = keys.reject { |key| I18n.exists?("redbark_items.syncer.#{key}", locale, fallback: false) }
      assert_empty missing, "#{locale} lost its translated sync status for #{missing.join(", ")}"
    end
    assert_equal "%{count} kontoer må settes opp...".sub("%{count}", "3"), I18n.t("redbark_items.syncer.accounts_need_setup", locale: :nb, count: 3)
  end

  private

    def mock_sync
      sync = mock("sync")
      sync.stubs(:respond_to?).with(:status_text).returns(true)
      sync.stubs(:respond_to?).with(:sync_stats).returns(true)
      sync.stubs(:sync_stats).returns({})
      sync.stubs(:id).returns(nil)
      sync.stubs(:created_at).returns(Time.current)
      sync.stubs(:window_start_date).returns(nil)
      sync.stubs(:window_end_date).returns(nil)
      sync.stubs(:update!)
      sync
    end
end
