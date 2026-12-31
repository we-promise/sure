require "test_helper"

# A vest's tax linked to the bank's pending copy, synced beside a new charge of
# the same amount that the provider lists first. SimpleFIN's cases are in
# SimplefinAccount::Transactions::ProcessorVestTaxTest.
class Account::VestTaxSyncTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = Account.create!(family: @family, name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.create!)

    # 100 shares at 10 with 30 withheld, so its one tax is 300.
    form = Trade::VestForm.new(account: @account, date: 1.day.ago.to_date, manual_ticker: "AAPL", vested_qty: 100, units_withheld: 30, price: 10)
    assert form.save, form.errors.full_messages.to_sentence
    @vest = form.entry
    @tax = @vest.vest_parts.find { |part| part.amount.positive? }
  end

  test "Akahu: another charge doesn't take a vest's tax while the tax is still pending" do
    # Akahu sends pending rows without an id.
    pending_tax = akahu_row("tax").except(:_id).merge(_pending: true)
    sync_akahu(pending_tax)
    linked_id = @tax.reload.external_id
    assert linked_id.start_with?("akahu_pending_")

    entry = AkahuEntry::Processor.new(pending_tax, akahu_account: @akahu_account).process
    assert_equal @tax, entry, "the pending row sent again is the same entry"

    2.times { sync_akahu(akahu_row("withdrawal"), pending_tax) }
    assert_equal({ linked_id => @vest.id, "akahu_withdrawal" => nil }, links)

    # The withdrawal is stored by now, so only the tax is new when it books.
    2.times { sync_akahu(akahu_row("withdrawal"), akahu_row("tax")) }
    assert_equal({ "akahu_tax" => @vest.id, "akahu_withdrawal" => nil }, links)
    assert_deleting_the_vest_leaves "akahu_withdrawal"
  end

  test "Akahu: a withdrawal and the tax booking in one sync keep to their own entries" do
    sync_akahu(akahu_row("tax").merge(_pending: true))
    2.times { sync_akahu(akahu_row("withdrawal"), akahu_row("tax")) }

    assert_equal({ "akahu_tax" => @vest.id, "akahu_withdrawal" => nil }, links)
  end

  test "Akahu: a withdrawal that reads the same as a tax booked under its pending id keeps its own entry" do
    rows = [ akahu_row("withdrawal", description: "tax"), akahu_row("tax") ]
    [ rows, rows.reverse ].each do |order|
      sync_akahu(akahu_row("tax").merge(_pending: true))
      2.times { sync_akahu(*order) }

      assert_equal({ "akahu_tax" => @vest.id, "akahu_withdrawal" => nil }, links)
      @account.entries.find_by!(external_id: "akahu_withdrawal").destroy!
    end
  end

  test "Akahu: a tax booked under its own id with other text still replaces its pending copy" do
    sync_akahu(akahu_row("tax").except(:_id).merge(_pending: true))
    sync_akahu(akahu_row("booked", description: "Tax withheld"))

    assert_equal({ "akahu_booked" => @vest.id }, links)
  end

  test "Lunchflow: another charge doesn't take a vest's tax the provider still lists, pending or booked" do
    sync_lunchflow(lunchflow_row("tax", isPending: true))
    assert_equal "lunchflow_tax", @tax.reload.external_id

    2.times { sync_lunchflow(lunchflow_row("withdrawal"), lunchflow_row("tax", isPending: true)) }
    assert_equal({ "lunchflow_tax" => @vest.id, "lunchflow_withdrawal" => nil }, links)

    2.times { sync_lunchflow(lunchflow_row("second"), lunchflow_row("withdrawal"), lunchflow_row("tax")) }
    assert_equal({ "lunchflow_tax" => @vest.id, "lunchflow_withdrawal" => nil, "lunchflow_second" => nil }, links)
    assert_deleting_the_vest_leaves "lunchflow_withdrawal", "lunchflow_second"
  end

  test "Lunchflow: a withdrawal and the tax booking in one sync keep to their own entries" do
    sync_lunchflow(lunchflow_row("tax", isPending: true))
    2.times { sync_lunchflow(lunchflow_row("withdrawal"), lunchflow_row("tax")) }

    assert_equal({ "lunchflow_tax" => @vest.id, "lunchflow_withdrawal" => nil }, links)
  end

  test "Lunchflow: a withdrawal at the same merchant as a tax booked under its pending id keeps its own entry" do
    rows = [ lunchflow_row("withdrawal", merchant: "Broker").merge(description: "Cash out"), lunchflow_row("tax", merchant: "Broker") ]
    [ rows, rows.reverse ].each do |order|
      sync_lunchflow(lunchflow_row("tax", merchant: "Broker", isPending: true))
      2.times { sync_lunchflow(*order) }

      assert_equal({ "lunchflow_tax" => @vest.id, "lunchflow_withdrawal" => nil }, links)
      @account.entries.find_by!(external_id: "lunchflow_withdrawal").destroy!
    end

    sync_lunchflow(lunchflow_row("tax", merchant: "Broker", isPending: true))
    sync_lunchflow(*rows)
    assert_deleting_the_vest_leaves "lunchflow_withdrawal"
  end

  test "Lunchflow: a withdrawal at the tax's merchant doesn't take the tax while it is still pending" do
    tax = lunchflow_row("tax", merchant: "Broker").merge(description: "Tax withheld")
    withdrawal = lunchflow_row("withdrawal", merchant: "Broker").merge(description: "Cash out")
    sync_lunchflow(tax.merge(isPending: true))
    2.times { sync_lunchflow(withdrawal, tax.merge(isPending: true)) }
    assert_equal({ "lunchflow_tax" => @vest.id, "lunchflow_withdrawal" => nil }, links)

    2.times { sync_lunchflow(withdrawal, tax) }
    assert_equal({ "lunchflow_tax" => @vest.id, "lunchflow_withdrawal" => nil }, links)
    assert_deleting_the_vest_leaves "lunchflow_withdrawal"
  end

  test "Lunchflow: a tax booked under a new id while its pending copy is still listed is one charge" do
    tax = lunchflow_row("tax", merchant: "Broker").merge(description: "Tax withheld")
    sync_lunchflow(tax.merge(isPending: true))
    sync_lunchflow(tax.merge(isPending: true), tax.merge(id: "booked"), lunchflow_row("other", merchant: "Broker").merge(description: "Cash out"))

    assert_equal({ "lunchflow_booked" => @vest.id, "lunchflow_other" => nil }, links)
  end

  test "Lunchflow: a tax whose pending copy is gone is found when it books with a new id and other text" do
    [ lunchflow_row("tax", isPending: true), lunchflow_row("tax", isPending: true).except(:id) ].each_with_index do |pending_tax, index|
      sync_lunchflow(pending_tax)
      2.times { sync_lunchflow(lunchflow_row("booked_#{index}", merchant: "Tax withheld")) }

      assert_equal @vest.id, links["lunchflow_booked_#{index}"]
      assert_equal index + 1, links.size, "the pending copy isn't a charge of its own"

      @tax.reload.update!(external_id: nil, source: nil)
    end
  end

  test "Lunchflow: a tax whose pending copy is gone goes to the booking that reads the same, in either order" do
    pending_tax = lunchflow_row("pending", merchant: "Broker", isPending: true).merge(description: "Tax withheld")
    rows = [ lunchflow_row("withdrawal", merchant: "Broker").merge(description: "Cash out"),
             lunchflow_row("booked", merchant: "Broker").merge(description: "Tax withheld") ]

    [ rows, rows.reverse ].each do |order|
      sync_lunchflow(pending_tax)
      2.times { sync_lunchflow(*order) }
      assert_equal({ "lunchflow_booked" => @vest.id, "lunchflow_withdrawal" => nil }, links)

      unlink_tax_and_remove "lunchflow_withdrawal"
    end

    sync_lunchflow(pending_tax)
    2.times { sync_lunchflow(*rows) }
    assert_deleting_the_vest_leaves "lunchflow_withdrawal"
  end

  test "Akahu: a tax whose pending copy is gone goes to the booking that reads the same, in either order" do
    rows = [ akahu_row("withdrawal"), akahu_row("booked", description: "tax") ]

    [ rows, rows.reverse ].each do |order|
      sync_akahu(akahu_row("tax").except(:_id).merge(_pending: true))
      2.times { sync_akahu(*order) }
      assert_equal({ "akahu_booked" => @vest.id, "akahu_withdrawal" => nil }, links)

      unlink_tax_and_remove "akahu_withdrawal"
    end
  end

  test "Lunchflow: another charge doesn't take a tax still listed as pending without an id" do
    pending_tax = lunchflow_row("tax", isPending: true).except(:id)
    sync_lunchflow(pending_tax)
    linked_id = @tax.reload.external_id

    2.times { sync_lunchflow(lunchflow_row("withdrawal"), pending_tax) }
    assert_equal({ linked_id => @vest.id, "lunchflow_withdrawal" => nil }, links)

    2.times { sync_lunchflow(lunchflow_row("withdrawal"), lunchflow_row("booked")) }
    assert_equal({ "lunchflow_booked" => @vest.id, "lunchflow_withdrawal" => nil }, links)
    assert_deleting_the_vest_leaves "lunchflow_withdrawal"
  end

  private
    def akahu_row(id, description: id)
      { _id: id, date: @vest.date.iso8601, amount: -300, description: description }
    end

    def sync_akahu(*rows)
      @akahu_account ||= link(AkahuAccount.create!(name: "Brokerage", account_id: "acc_vest", currency: "USD",
        akahu_item: AkahuItem.create!(family: @family, name: "Akahu", app_token: "app", user_token: "user")))
      sync(@akahu_account, rows)
    end

    def lunchflow_row(id, isPending: false, merchant: id)
      { id: id, date: @vest.date.iso8601, amount: -300, currency: "USD", merchant: merchant, description: merchant, isPending: isPending }
    end

    def sync_lunchflow(*rows)
      @lunchflow_account ||= link(LunchflowAccount.create!(name: "Brokerage", account_id: "lf_vest", currency: "USD",
        lunchflow_item: LunchflowItem.create!(family: @family, name: "Lunchflow", api_key: "key")))
      Rails.configuration.x.lunchflow.stubs(:include_pending).returns(true)
      # Through the importer, which decides which stored rows outlive a response.
      result = LunchflowItem::Importer.new(@lunchflow_account.lunchflow_item, lunchflow_provider: stub(get_account_transactions: { transactions: rows }, get_account_holdings: { holdings: [] }, get_account_balance: {}))
        .send(:fetch_and_store_transactions, @lunchflow_account.reload)
      assert result[:success], result[:error]
      process(@lunchflow_account)
    end

    def unlink_tax_and_remove(external_id)
      @tax.reload.update!(external_id: nil, source: nil)
      @account.entries.find_by!(external_id: external_id).destroy!
    end

    def link(provider_account)
      AccountProvider.create!(account: @account, provider: provider_account)
      provider_account
    end

    def sync(provider_account, rows)
      provider_account.update!(raw_transactions_payload: rows)
      process(provider_account)
    end

    def process(provider_account)
      result = provider_account.class::Transactions::Processor.new(provider_account.class.find(provider_account.id)).process
      assert_empty result[:errors]
    end

    def charges = Entry.where(account_id: @account.id, entryable_type: "Transaction", amount: 300)

    def links = charges.pluck(:external_id, :vest_entry_id).to_h

    def assert_deleting_the_vest_leaves(*external_ids)
      @vest.reload.destroy_unless_split_part_transferred!
      assert_equal external_ids.sort, charges.pluck(:external_id).sort
    end
end
