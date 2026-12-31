require "test_helper"

# The stored payload keeps a pending row after its booked copy came under another
# id, so every later sync reads it again.
class SimplefinAccount::Transactions::ProcessorSettledPendingTest < ActiveSupport::TestCase
  setup do
    Setting.stubs(:syncs_include_pending).returns(true)
    @account = Account.create!(family: families(:dylan_family), name: "Checking", currency: "USD", balance: 0, accountable: Depository.create!(subtype: :checking))
    @item = SimplefinItem.create!(family: @account.family, name: "Test SimpleFIN", access_url: "https://example.com/access")
    @simplefin_account = SimplefinAccount.create!(simplefin_item: @item, name: "Checking", account_id: "ACT-settled", currency: "USD", account_type: "checking", current_balance: 0)
    AccountProvider.create!(account: @account, provider: @simplefin_account)
  end

  test "a pending charge that booked under a new id isn't added again" do
    sync(row("pending", pending: true))
    3.times do
      sync(row("booked"))
      assert_equal [ "simplefin_booked" ], charges
    end
  end

  test "a pending charge the user merged into its booking isn't added again" do
    sync(row("pending", pending: true))
    sync(row("booked", amount: "-60.00"))
    pending, booked = %w[pending booked].map { |id| @account.entries.find_by!(external_id: "simplefin_#{id}") }
    pending.transaction.update!(extra: pending.transaction.extra.merge("potential_posted_match" => { "entry_id" => booked.id }))
    assert pending.transaction.merge_with_duplicate!

    2.times do
      sync(row("booked", amount: "-60.00"))
      assert_equal [ "simplefin_booked" ], charges
    end
  end

  test "a pending charge whose link went to another charge is still added when it books under its own id" do
    sync(row("pending", pending: true))
    sync(row("other"), row("pending", pending: true))
    assert_equal [ "simplefin_other" ], charges

    sync(row("other"), row("pending"))
    assert_equal [ "simplefin_other", "simplefin_pending" ], charges
  end

  private
    def row(id, pending: false, amount: "-50.00")
      day = 2.days.ago.beginning_of_day.to_i
      { id: id, posted: pending ? 0 : day, transacted_at: day, amount: amount, description: "Store", payee: "Store", memo: "", pending: pending }
    end

    def sync(*rows)
      SimplefinItem::Importer.new(@item, simplefin_provider: mock(), sync: Sync.create!(syncable: @item))
        .send(:import_account, { id: "ACT-settled", name: "Checking", currency: "USD", balance: "0", transactions: rows })
      SimplefinAccount::Transactions::Processor.new(SimplefinAccount.find(@simplefin_account.id)).process
    end

    # What reports count: entries left out as duplicates aren't here.
    def charges = @account.entries.where(source: "simplefin", excluded: false).pluck(:external_id).sort
end
