require "test_helper"

# A vest's tax linked to the bank's pending copy, while another charge of the
# same amount books first.
class SimplefinAccount::Transactions::ProcessorVestTaxTest < ActiveSupport::TestCase
  setup do
    Setting.stubs(:syncs_include_pending).returns(true)
    @account = Account.create!(family: families(:dylan_family), name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.create!)
    @item = SimplefinItem.create!(family: @account.family, name: "Test SimpleFIN", access_url: "https://example.com/access")
    @simplefin_account = SimplefinAccount.create!(simplefin_item: @item, name: "Brokerage", account_id: "ACT-vest", currency: "USD", account_type: "investment", current_balance: 0)
    AccountProvider.create!(account: @account, provider: @simplefin_account)

    # 100 shares at 10 with 30 withheld, so its one tax is 300.
    form = Trade::VestForm.new(account: @account, date: 1.day.ago.to_date, manual_ticker: "AAPL", vested_qty: 100, units_withheld: 30, price: 10)
    assert form.save, form.errors.full_messages.to_sentence
    @vest = form.entry
    @tax = @vest.vest_parts.find { |part| part.amount.positive? }

    sync(row("tax", pending: true))
    assert_equal "simplefin_tax", @tax.reload.external_id
  end

  test "a charge that books while a vest's tax is still pending doesn't take the tax's link" do
    # Synced twice, as each sync sends both again.
    2.times { sync(row("withdrawal"), row("tax", pending: true)) }
    assert_equal({ "simplefin_tax" => @vest.id, "simplefin_withdrawal" => nil }, links)

    2.times { sync(row("withdrawal"), row("tax")) }
    assert_equal({ "simplefin_tax" => @vest.id, "simplefin_withdrawal" => nil }, links)
    assert_equal @tax.id, @account.entries.find_by!(external_id: "simplefin_tax").id

    withdrawal = @account.entries.find_by!(external_id: "simplefin_withdrawal")
    @vest.reload.destroy_unless_split_part_transferred!
    assert_equal [ withdrawal ], charges.to_a, "deleting the vest leaves the other charge"
  end

  test "a vest's tax that books under a new id is still found after another charge booked first" do
    sync(row("withdrawal"), row("tax", pending: true))
    sync(row("withdrawal"), row("tax_booked"))

    assert_equal "simplefin_tax_booked", @tax.reload.external_id
    assert_nil @account.entries.find_by!(external_id: "simplefin_withdrawal").vest_entry_id
  end

  test "a vest's tax whose pending copy is gone goes to the booking that reads the same" do
    2.times { sync(row("withdrawal"), row("tax_booked", description: "tax")) }

    assert_equal "simplefin_tax_booked", @tax.reload.external_id
    assert_nil links.fetch("simplefin_withdrawal")

    @vest.reload.destroy_unless_split_part_transferred!
    assert_includes charges.pluck(:external_id), "simplefin_withdrawal"
  end

  test "an older payment that reads the same as a vest's pending tax doesn't let another charge take it" do
    sync(row("older", description: "tax", posted: 30.days.ago), row("withdrawal"), row("tax", pending: true))

    assert_equal({ "simplefin_tax" => @vest.id, "simplefin_withdrawal" => nil, "simplefin_older" => nil }, links)
  end

  test "a vest's tax booked under a new id while its pending copy is still listed is one charge" do
    sync(row("tax_booked", description: "tax"), row("tax", pending: true))

    assert_equal({ "simplefin_tax_booked" => @vest.id }, links)
  end

  private
    def row(id, pending: false, description: id, posted: Time.current)
      { id: id, posted: pending ? 0 : posted.beginning_of_day.to_i, transacted_at: (posted - 1.day).beginning_of_day.to_i,
        amount: "-300.00", description: description, payee: description, memo: "", pending: pending }
    end

    def sync(*rows)
      SimplefinItem::Importer.new(@item, simplefin_provider: mock(), sync: Sync.create!(syncable: @item))
        .send(:import_account, { id: "ACT-vest", name: "Brokerage", currency: "USD", balance: "0", transactions: rows })
      SimplefinAccount::Transactions::Processor.new(SimplefinAccount.find(@simplefin_account.id)).process
    end

    def charges = Entry.where(account_id: @account.id, entryable_type: "Transaction", amount: 300)

    def links = charges.pluck(:external_id, :vest_entry_id).to_h
end
