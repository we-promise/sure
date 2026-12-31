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

  test "a pending charge isn't added again when only its booking names the payee" do
    pending, booked = row("pending", pending: true, payee: ""), row("booked", payee: "Coffee Shop")
    [ pending, booked ].each { |charge| charge[:description] = "COFFEE PONSONBY" }

    sync(pending)
    3.times do
      sync(booked)
      assert_equal [ "simplefin_booked" ], charges
    end
  end

  test "a pending charge with only a memo isn't added again" do
    pending, booked = [ row("pending", pending: true, payee: ""), row("booked", payee: "") ].each { |charge| charge[:memo] = "CHECK CARD COFFEE" }

    sync(pending)
    3.times do
      sync(booked)
      assert_equal [ "simplefin_booked" ], charges
    end
  end

  test "the pending cleanup leaves another store's charge alone beside a settled one" do
    pending = row("pending", pending: true)
    sync(pending)
    sync(row("other"), pending)
    3.times do
      sync(row("other"), pending, row("cafe", pending: true, payee: "Cafe"))
      assert_equal %w[simplefin_cafe simplefin_other], charges
    end
  end

  test "a repeat purchase takes its own pending row after the cleanup settled the earlier one" do
    earlier = [ row("booked", days_ago: 3), row("pending", pending: true, days_ago: 3) ]
    sync(earlier.last)
    3.times { sync(*earlier) }
    sync(*earlier, row("again", pending: true, days_ago: 1))
    again = @account.entries.find_by!(external_id: "simplefin_again")

    2.times do
      sync(*earlier, row("booked2", days_ago: 1))
      assert_equal %w[simplefin_booked simplefin_booked2], charges
      assert_equal "simplefin_booked2", again.reload.external_id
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

  test "a pending charge that books under its own id leaves another pending charge its entry and category" do
    other = row("other", days_ago: 3)
    pending = row("pending", pending: true, days_ago: 3)
    sync(pending)
    sync(other, pending)

    # Dated after the other booking, or the pending cleanup would hide it before it can be claimed.
    cafe = row("cafe", pending: true, payee: "Cafe")
    sync(other, pending, cafe)
    entry = @account.entries.find_by!(external_id: "simplefin_cafe")
    category = categories(:food_and_drink)
    entry.transaction.update!(category: category)

    booked = row("pending", days_ago: 1)
    sync(other, booked, cafe)
    assert_equal "simplefin_cafe", entry.reload.external_id

    2.times do
      sync(other, booked, row("cafe", payee: "Cafe", days_ago: 1))
      assert_equal %w[simplefin_cafe simplefin_other simplefin_pending], charges
      assert_equal [ "simplefin_cafe", "Cafe", category ], [ entry.reload.external_id, entry.name, entry.transaction.category ]
      assert_nil @account.entries.find_by!(external_id: "simplefin_pending").transaction.category
    end
  end

  test "a pending charge that books under its own id takes the entry the user typed in for it" do
    sync(row("pending", pending: true))
    sync(row("other"), row("pending", pending: true))
    typed = @account.entries.create!(name: "Typed in", date: 2.days.ago.to_date, amount: 50, currency: "USD", entryable: Transaction.new)

    2.times do
      sync(row("other"), row("pending"))
      assert_equal [ "simplefin_other", "simplefin_pending" ], charges
      assert_equal "simplefin_pending", typed.reload.external_id
      assert_equal 2, Entry.where(account: @account).count
    end
  end

  test "a pending charge listed beside another booking takes the user's bill when it books" do
    sync(row("pending", pending: true))
    sync(row("other"))
    bill = @account.entries.create!(name: "My bill", date: 3.days.from_now.to_date, amount: 50, currency: "USD", entryable: Transaction.new)
    sync(row("other"), row("pending", pending: true))
    assert_equal [ "simplefin_other" ], charges

    travel_to 3.days.from_now do
      2.times do
        sync(row("other", days_ago: 5), row("pending", days_ago: 0))
        assert_equal [ "simplefin_other", "simplefin_pending" ], charges
        assert_equal "simplefin_pending", bill.reload.external_id
        assert_equal 2, Entry.where(account: @account).count
      end
    end
  end

  private
    def row(id, pending: false, amount: "-50.00", payee: "Store", days_ago: 2)
      day = days_ago.days.ago.beginning_of_day.to_i
      { id: id, posted: pending ? 0 : day, transacted_at: day, amount: amount, description: payee, payee: payee, memo: "", pending: pending }
    end

    def sync(*rows)
      SimplefinItem::Importer.new(@item, simplefin_provider: mock(), sync: Sync.create!(syncable: @item))
        .send(:import_account, { id: "ACT-settled", name: "Checking", currency: "USD", balance: "0", transactions: rows })
      SimplefinAccount::Transactions::Processor.new(SimplefinAccount.find(@simplefin_account.id)).process
    end

    # What reports count: entries left out as duplicates aren't here.
    def charges = @account.entries.where(source: "simplefin", excluded: false).pluck(:external_id).sort
end
