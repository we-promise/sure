require "test_helper"

class Property::AvmImportTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @import = Property::AvmImport.new(
      family: @family,
      owner: users(:family_admin),
      provider_key: "tapline",
      name: "Taylor St condo",
      address_attributes: { line1: "1426 Taylor St #2", locality: "San Francisco", region: "CA", postal_code: "94133" }
    )
  end

  def valuation_with_history(history)
    Provider::PropertyValuationConcept::PropertyValuation.new(
      valuation: 1_104_700, currency: "USD", property_type: "condominium", year_built: 1961, area_value: 985, area_unit: "sqft",
      history: history
    )
  end

  test "keeps imported history out of the purchase value" do
    account = @import.create_account(valuation_with_history([ [ 10.years.ago.to_date, 800_000.to_d ], [ 1.year.ago.to_date, 1_050_000.to_d ] ]), preview_id: SecureRandom.uuid)
    property = account.property

    assert_equal 3, account.entries.valuations.count
    assert_equal 2, account.entries.where(source: Property::AVM_HISTORY_SOURCE).count
    assert_equal 1_104_700, property.purchase_price.amount
  end

  test "confirming the same preview again returns its account without a second import" do
    preview_id = SecureRandom.uuid
    data = valuation_with_history([ [ 10.years.ago.to_date, 800_000.to_d ] ])
    account = @import.create_account(data, preview_id: preview_id)

    assert_no_difference [ -> { Account.count }, -> { Entry.count } ] do
      assert_equal account, @import.create_account(data, preview_id: preview_id)
    end
  end

  test "a repeated confirm schedules a sync for the account it returns" do
    preview_id = SecureRandom.uuid
    data = valuation_with_history([ [ 10.years.ago.to_date, 800_000.to_d ] ])
    account = @import.create_account(data, preview_id: preview_id)

    Account.any_instance.expects(:sync_later).once
    @import.create_account(data, preview_id: preview_id)
  end

  test "a repeated confirm refuses an account that is being deleted" do
    preview_id = SecureRandom.uuid
    data = valuation_with_history([ [ 10.years.ago.to_date, 800_000.to_d ] ])
    @import.create_account(data, preview_id: preview_id).update_column(:status, "pending_deletion")

    assert_no_difference -> { Account.count } do
      assert_raises(Property::AvmImport::Error) { @import.create_account(data, preview_id: preview_id) }
    end
  end

  test "default sharing rolls back with the account when it fails" do
    @family.update!(default_account_sharing: "shared")
    Account.any_instance.stubs(:auto_share_with_family!).raises(ActiveRecord::StatementInvalid, "share failed")

    assert_no_difference -> { Account.count } do
      assert_raises(ActiveRecord::StatementInvalid) do
        @import.create_account(valuation_with_history([]), preview_id: SecureRandom.uuid)
      end
    end
  end

  test "a purchase value the user records counts, even after older imported history" do
    account = @import.create_account(valuation_with_history([ [ 10.years.ago.to_date, 800_000.to_d ], [ 3.years.ago.to_date, 950_000.to_d ] ]), preview_id: SecureRandom.uuid)

    account.create_reconciliation(balance: 900_000, date: 5.years.ago.to_date)
    assert_equal 900_000, account.property.reload.purchase_price.amount

    account.create_reconciliation(balance: 780_000, date: 10.years.ago.to_date)
    assert_equal 780_000, account.property.reload.purchase_price.amount
  end

  test "a history point on the current valuation's date is skipped even when the import crosses midnight" do
    valued_on = Date.new(2026, 12, 10)
    travel_to valued_on.end_of_day - 1.second
    test_case = self
    @import.singleton_class.prepend(Module.new do
      define_method(:backfill_valuation_history!) do |*args, **options|
        test_case.travel 2.seconds
        super(*args, **options)
      end
    end)

    account = @import.create_account(valuation_with_history([ [ valued_on.prev_month, 1_090_000.to_d ], [ valued_on, 1_000_000.to_d ] ]), preview_id: SecureRandom.uuid)

    assert_equal valued_on.next_day, Date.current
    current = account.entries.valuations.find_by!(date: valued_on)
    assert_equal 1_104_700, current.amount
    assert_nil current.source
    assert_equal 1_104_700, account.property.purchase_price.amount
    assert_equal [ valued_on.prev_month ], account.entries.where(source: Property::AVM_HISTORY_SOURCE).pluck(:date)
  end

  test "a failed history import creates nothing and is logged for support" do
    failing_date = 2.years.ago.to_date

    assert_no_difference -> { Account.count } do
      assert_difference -> { DebugLogEntry.where(provider_key: "tapline", category: "provider_sync_error").count }, 1 do
        assert_raises(Property::AvmImport::Error) do
          @import.create_account(valuation_with_history([ [ failing_date, nil ] ]), preview_id: SecureRandom.uuid)
        end
      end
    end

    log = DebugLogEntry.where(provider_key: "tapline").last
    assert_equal @family, log.family
    assert_equal failing_date.iso8601, log.metadata["date"]
    assert_match(/Valuation history import failed/, log.message)
  end
end
