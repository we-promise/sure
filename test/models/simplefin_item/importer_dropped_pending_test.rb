require "test_helper"

class SimplefinItem::ImporterDroppedPendingTest < ActiveSupport::TestCase
  setup do
    Setting.stubs(:syncs_include_pending).returns(true)
    @account = Account.create!(family: families(:dylan_family), name: "Checking", currency: "USD", balance: 0, accountable: Depository.new(subtype: "checking"))
    @item = SimplefinItem.create!(family: @account.family, name: "SimpleFIN", access_url: "https://example.com/access")
    # Requests start 30 days before the last sync.
    @item.stubs(:last_synced_at).returns(1.day.ago)
    @simplefin_account = @item.simplefin_accounts.create!(name: "Checking", account_id: "checking", currency: "USD", account_type: "checking", current_balance: 0)
    AccountProvider.create!(account: @account, provider: @simplefin_account)
  end

  test "a pending charge that books under a new id isn't added again" do
    sync(row("pending", pending: true))

    3.times do
      sync(row("booked"))
      assert_equal [ "simplefin_booked" ], @account.entries.reload.pluck(:external_id)
    end
  end

  test "a pending row goes once the bank leaves it out, and a booked row stays" do
    sync(row("old"), row("pending", pending: true), row("listed", pending: true))
    sync(row("booked"), row("listed", pending: true))

    assert_equal %w[booked listed old], stored_ids
  end

  test "a pending row older than the request stays" do
    sync(row("pending", pending: true, days_ago: 40))
    sync(row("booked"))

    assert_equal %w[booked pending], stored_ids
  end

  test "a pending row without a date stays" do
    sync(row("pending", pending: true).merge(posted: nil, transacted_at: nil))
    sync(row("booked"))

    assert_equal %w[booked pending], stored_ids
  end

  test "a pending row stays when the response reports an error" do
    sync(row("pending", pending: true))

    [ { errors: [ "Connection to My Bank may need attention" ] }, { errlist: [ { code: "con.auth", msg: "Action required" } ] }, { error: "Partial data" } ].each do |error|
      sync(row("booked"), **error)
      assert_equal %w[booked pending], stored_ids
    end
  end

  test "a pending row stays when the request leaves out pending charges" do
    sync(row("pending", pending: true))
    Setting.stubs(:syncs_include_pending).returns(false)
    sync(row("booked"))

    assert_equal %w[booked pending], stored_ids
  end

  test "a pending row stays when only the request without dates lists it" do
    pending = row("pending", pending: true)
    sync(pending)
    sync(row("booked"), undated: [ pending ])

    assert_equal %w[booked pending], stored_ids
  end

  test "a response older than the stored one doesn't remove a pending row" do
    sync(row("pending", pending: true))
    @simplefin_account.reload.update!(account_requested_at: 1.hour.from_now)
    sync(row("booked"))

    assert_equal %w[booked pending], stored_ids
  end

  private
    def row(id, pending: false, days_ago: 2)
      day = days_ago.days.ago.beginning_of_day.to_i
      { id: id, posted: pending ? 0 : day, transacted_at: day, amount: "-50.00", description: id, payee: "Store", pending: pending }
    end

    # Runs a sync in which the bank returns these rows, and `undated` to the request without dates.
    def sync(*rows, undated: rows, **errors)
      provider = Object.new
      provider.define_singleton_method(:get_accounts) do |_access_url, start_date: nil, end_date: nil, pending: nil|
        { accounts: [ { id: "checking", name: "Checking", currency: "USD", balance: "0", transactions: start_date ? rows : undated } ], **errors }
      end

      SimplefinItem::Importer.new(@item, simplefin_provider: provider, sync: Sync.create!(syncable: @item)).send(:import_regular_sync)
      SimplefinAccount::Transactions::Processor.new(SimplefinAccount.find(@simplefin_account.id)).process
    end

    def stored_ids
      @simplefin_account.reload.raw_transactions_payload.pluck("id").sort
    end
end
