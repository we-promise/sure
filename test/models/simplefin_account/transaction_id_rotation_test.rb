require "test_helper"

# replaced_account: a reissued card arrives as a new SimpleFIN account whose feed
# repeats recent history under new ids. Its entries move onto those ids, and the
# import that follows updates them instead of adding copies.
class SimplefinAccount::TransactionIdRotationTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = SimplefinItem.create!(family: @family, name: "SF Conn", access_url: "https://example.com/access")
    @account = @family.accounts.create!(name: "Checking", currency: "USD", balance: 0, accountable: Depository.create!(subtype: :checking))
    @old_sfa = @item.simplefin_accounts.create!(name: "Checking", account_id: "OLD", currency: "USD", current_balance: 0, account_type: "checking")
    @new_sfa = @item.simplefin_accounts.create!(name: "Checking", account_id: "NEW", currency: "USD", current_balance: 0, account_type: "checking")
    AccountProvider.create!(account: @account, provider: @old_sfa)
    @day = 20.days.ago.to_date
  end

  def at(days)
    (@day + days).to_time(:utc).to_i
  end

  def row(id, days, amount: "-18.00", description: "BOOKSHOP", payee: "Shop", memo: "", currency: nil, pending: false, posted: pending ? 0 : at(days), transacted_at: at(days))
    { id: id, posted: posted, transacted_at: transacted_at, amount: amount, description: description, payee: payee, memo: memo, currency: currency, pending: pending }.compact
  end

  def import_stale_pending(*rows)
    import_old(*rows)
    Entry.auto_exclude_stale_pending(account: @account, mark: true)
  end

  def import_old(*rows)
    @old_sfa.update!(raw_transactions_payload: rows)
    SimplefinAccount::Transactions::Processor.new(@old_sfa.reload).process
  end

  # What "Change SimpleFIN account" does: move the link, then re-key.
  def relink(*rows, replaced_account: true)
    @new_sfa.update!(raw_transactions_payload: rows)
    AccountProvider.find_by!(provider: @old_sfa).update!(provider: @new_sfa)
    SimplefinAccount::TransactionIdRotation.new(@old_sfa.raw_transactions_payload, rows, replaced_account: replaced_account).rekey_entries!(@account)
  end

  def import_new
    SimplefinAccount::Transactions::Processor.new(@new_sfa.reload).process
  end

  def entry(id)
    @account.entries.find_by!(external_id: "simplefin_#{id}")
  end

  def external_ids
    @account.entries.order(:external_id).pluck(:external_id)
  end

  test "a booked overlap moves to the new ids; other descriptions and repeats beyond the new count stay" do
    import_old(row("O1", 0), row("O2", 0, description: "GROCER"), row("R1", 1, amount: "-5.00"), row("R2", 1, amount: "-5.00"), row("R3", 1, amount: "-5.00"))

    assert_equal 3, relink(row("N1", 0), row("N2", 0, description: "TRANSIT"), row("S1", 1, amount: "-5.00"), row("S2", 1, amount: "-5.00"))
    import_new

    assert_equal %w[simplefin_N1 simplefin_N2 simplefin_O2 simplefin_R3 simplefin_S1 simplefin_S2], external_ids
  end

  test "booked rows differing in posted date, currency or invoice memo are not paired" do
    import_old(row("O1", 0), row("O2", 1, currency: "USD"), row("O3", 2, description: "", payee: "", memo: "INV 1"))

    assert_equal 0, relink(row("N1", 0, posted: at(1)), row("N2", 1, currency: "EUR"), row("N3", 2, description: "", payee: "", memo: "INV 2"))
  end

  test "a lingering pending row does not take its booking's pair" do
    import_old(row("P1", 0, pending: true), row("B1", 0, posted: at(2)))
    booked = entry("B1")

    assert_equal 1, relink(row("N1", 0, posted: at(2)))
    assert_equal "simplefin_N1", booked.reload.external_id
  end

  test "a visible pending entry is not carried" do
    import_old(row("O1", 0, pending: true))

    assert_equal 0, relink(row("N1", 0, posted: at(2)))
    assert_equal %w[simplefin_O1], external_ids
  end

  test "a pending row pairs only on a transaction date both rows carry" do
    import_stale_pending(row("O1", 0, pending: true))

    assert_equal 0, relink(row("N1", 0, transacted_at: nil))
  end

  test "a new pending row is never paired and an id both feeds serve is untouched" do
    import_old(row("O1", 0), row("A", 1, amount: "-7.00"))

    assert_equal 0, relink(row("N1", 0, pending: true), row("A", 1, amount: "-7.00"), row("B", 1, amount: "-7.00"))
    assert_equal %w[simplefin_A simplefin_O1], external_ids
  end

  test "a stale pending the sync excluded is carried and ends visible and booked with the user's data" do
    import_stale_pending(row("O1", 0, pending: true))
    carried = entry("O1")
    assert carried.reload.auto_excluded_pending?
    category = @family.categories.create!(name: "Books #{SecureRandom.hex(3)}")
    carried.update!(notes: "gift")
    carried.lock_attr!(:notes)
    carried.transaction.update!(category: category)

    assert_equal 1, relink(row("N1", 0, posted: at(2)))
    import_new

    carried.reload
    assert_equal "simplefin_N1", carried.external_id
    refute carried.excluded?
    refute carried.transaction.pending?
    assert_equal "gift", carried.notes
    assert_equal category, carried.transaction.category
  end

  test "an excluded pending the import would keep hidden is not carried" do
    import_old(row("O1", 0, pending: true), row("O2", 0, amount: "-9.00", pending: true))
    entry("O1").update!(excluded: true) # the user's exclusion carries no mark
    Entry.auto_exclude_stale_pending(account: @account, mark: true)
    entry("O2").update_columns(import_locked: true) # stays excluded when it books

    assert_equal 0, relink(row("N1", 0), row("N2", 0, amount: "-9.00"))
    import_new

    assert_equal %w[simplefin_N1 simplefin_N2], @account.entries.where(excluded: false).order(:external_id).pluck(:external_id)
  end

  test "a pending row that stays does not take the booking its carried twin needs" do
    import_old(row("P1", 0, pending: true), row("P2", 0, pending: true))
    entry("P1").update!(excluded: true) # the user's exclusion carries no mark
    Entry.auto_exclude_stale_pending(account: @account, mark: true)
    carried = entry("P2")

    assert_equal 1, relink(row("N1", 0, posted: at(2)))
    assert_equal "simplefin_N1", carried.reload.external_id
    assert_equal "simplefin_P1", entry("P1").external_id
  end

  test "without replaced_account rows must match on posted date and pending state" do
    import_old(row("O1", 0, pending: true), row("O2", 1, amount: "-9.00"))

    assert_equal 0, relink(row("N1", 0), row("N2", 1, amount: "-9.00", posted: at(2)), replaced_account: false)
    assert_equal %w[simplefin_O1 simplefin_O2], external_ids
  end
end
