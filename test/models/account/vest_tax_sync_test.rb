require "test_helper"

# A vest's tax next to the bank's own copy of it, synced by each provider that
# sends pending charges to an investment account.
class Account::VestTaxSyncTest < ActiveSupport::TestCase
  PROVIDERS = %i[akahu lunchflow simplefin].freeze

  setup do
    Setting.stubs(:syncs_include_pending).returns(true)
    Rails.configuration.x.lunchflow.stubs(:include_pending).returns(true)
    @family = families(:dylan_family)
    @account = Account.create!(family: @family, name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.create!)
  end

  PROVIDERS.each do |provider|
    { "scheduled ahead" => 10.days, "entered on its day" => 0.days }.each do |entered, ahead|
      test "#{provider}: a pending tax that books under another id is one charge, for a vest #{entered}" do
        record_vest(ahead: ahead)

        2.times { sync(provider, row("tax_pending", pending: true)) }
        assert_equal({ nil => @vest.id }, charges, "the pending copy is neither linked nor added")

        # The bank dates the booking later than the vest, then lists both, in either order.
        booked = row("tax_booked", date: @vest.date + 3)
        2.times { sync(provider, booked) }
        2.times { sync(provider, row("tax_pending", pending: true), booked) }
        2.times { sync(provider, booked, row("tax_pending", pending: true)) }
        assert_equal({ id(provider, "tax_booked") => @vest.id }, charges)
        assert_equal [ @vest.date, 300 ], [ tax.date, tax.amount ]
      end
    end

    test "#{provider}: a pending and a booked tax first listed together are one charge" do
      record_vest
      2.times { sync(provider, row("tax_booked"), row("tax_pending", pending: true)) }

      assert_equal({ id(provider, "tax_booked") => @vest.id }, charges)
    end

    test "#{provider}: another charge keeps its own entry once the tax is linked, and outlives the vest" do
      record_vest
      sync(provider, row("tax"))
      2.times { sync(provider, row("tax"), row("withdrawal")) }
      assert_equal({ id(provider, "tax") => @vest.id, id(provider, "withdrawal") => nil }, charges)

      @vest.reload.destroy!
      assert_equal({ id(provider, "withdrawal") => nil }, charges)
    end

    # The accepted limit: the two can't be told apart, so the first to book is linked.
    test "#{provider}: another charge of the same amount that books first is counted once, and so is the tax" do
      record_vest
      2.times { sync(provider, row("withdrawal"), row("tax_pending", pending: true)) }
      assert_equal({ id(provider, "withdrawal") => @vest.id }, charges)

      2.times { sync(provider, row("withdrawal"), row("tax_booked")) }
      assert_equal({ id(provider, "withdrawal") => @vest.id, id(provider, "tax_booked") => nil }, charges)
    end

    [ %w[withdrawal tax], %w[tax withdrawal] ].each do |first, second|
      test "#{provider}: deleting a vest leaves both charges after the next sync when the #{first} booked first" do
        record_vest
        2.times { sync(provider, row(first), row("tax_pending", pending: true)) }
        2.times { sync(provider, row(first), row(second)) }
        assert_equal({ id(provider, first) => @vest.id, id(provider, second) => nil }, charges)

        # The bank no longer lists either; the rows stored from it are imported again.
        # A stored pending row can come back too, as after deleting any synced charge.
        @vest.reload.destroy!
        2.times { sync(provider) }
        assert_equal({ id(provider, first) => nil, id(provider, second) => nil }, charges.except(id(provider, "tax_pending")))
      end
    end
  end

  %i[lunchflow simplefin].each do |provider|
    test "#{provider}: a tax that books under its pending id is one charge" do
      record_vest
      2.times { sync(provider, row("tax", pending: true)) }
      2.times { sync(provider, row("tax", date: @vest.date + 1)) }

      assert_equal({ id(provider, "tax") => @vest.id }, charges)
    end
  end

  test "a withdrawal over a week after the vest isn't taken for a pending tax outside the fetch window" do
    record_vest(date: 8.days.ago.to_date)
    withdrawal = row("withdrawal", date: Date.current)

    sync(:lunchflow, row("tax_pending", pending: true))
    2.times { sync(:lunchflow, withdrawal) }
    assert_equal({ nil => @vest.id, "lunchflow_withdrawal" => nil }, charges)

    2.times { sync(:lunchflow, withdrawal, row("tax_booked", date: 2.days.ago.to_date)) }
    assert_equal({ "lunchflow_tax_booked" => @vest.id, "lunchflow_withdrawal" => nil }, charges)

    @vest.reload.destroy!
    assert_equal({ "lunchflow_withdrawal" => nil }, charges)
  end

  private
    # 100 shares at 10 with 30 withheld, so its one tax is 300.
    def record_vest(date: 4.days.ago.to_date, ahead: 0.days)
      travel_to(date.noon - ahead) do
        form = Trade::VestForm.new(account: @account, date: date, manual_ticker: "AAPL", vested_qty: 100, units_withheld: 30, price: 10)
        assert form.save, form.errors.full_messages.to_sentence
        @vest = form.entry
      end
    end

    def tax = @vest.reload.vest_parts.find { |part| part.amount.positive? }

    def charges = @account.entries.where(entryable_type: "Transaction", amount: 300).pluck(:external_id, :vest_entry_id).to_h

    def id(provider, name) = "#{provider}_#{name}"

    def row(name, date: @vest.date, pending: false) = { name: name, date: date, pending: pending }

    def sync(provider, *rows)
      send(:"sync_#{provider}", rows)
    end

    # Akahu gives its pending rows no id.
    def sync_akahu(rows)
      @akahu ||= link(AkahuAccount.create!(name: "Brokerage", account_id: "acc_vest", currency: "USD",
        akahu_item: AkahuItem.create!(family: @family, name: "Akahu", app_token: "app", user_token: "user")))
      pending, posted = rows.map { |row|
        { _id: (row[:name] unless row[:pending]), date: row[:date].iso8601, amount: -300, description: row[:name], _pending: row[:pending] }.compact
      }.partition { |row| row[:_pending] }
      AkahuItem::Importer.new(@akahu.akahu_item, akahu_provider: mock)
        .send(:store_transactions, @akahu.reload, posted_transactions: posted, pending_transactions: pending, replace_pending: true)
      assert_empty AkahuAccount::Transactions::Processor.new(AkahuAccount.find(@akahu.id)).process[:errors]
    end

    def sync_lunchflow(rows)
      @lunchflow ||= link(LunchflowAccount.create!(name: "Brokerage", account_id: "lf_vest", currency: "USD",
        lunchflow_item: LunchflowItem.create!(family: @family, name: "Lunchflow", api_key: "key")))
      listed = rows.map { |row|
        { id: row[:name], date: row[:date].iso8601, amount: -300, currency: "USD", merchant: row[:name], description: row[:name], isPending: row[:pending] }
      }
      provider = stub(get_account_transactions: { transactions: listed }, get_account_holdings: { holdings: [] }, get_account_balance: {})
      result = LunchflowItem::Importer.new(@lunchflow.lunchflow_item, lunchflow_provider: provider).send(:fetch_and_store_transactions, @lunchflow.reload)
      assert result[:success], result[:error]
      assert_empty LunchflowAccount::Transactions::Processor.new(LunchflowAccount.find(@lunchflow.id)).process[:errors]
    end

    def sync_simplefin(rows)
      @simplefin ||= link(SimplefinAccount.create!(name: "Brokerage", account_id: "ACT-vest", currency: "USD", account_type: "investment", current_balance: 0,
        simplefin_item: SimplefinItem.create!(family: @family, name: "SimpleFIN", access_url: "https://example.com/access")))
      listed = rows.map { |row|
        day = row[:date].beginning_of_day.to_i
        { id: row[:name], posted: row[:pending] ? 0 : day, transacted_at: day, amount: "-300.00", description: row[:name], payee: row[:name], memo: "", pending: row[:pending] }
      }
      SimplefinItem::Importer.new(@simplefin.simplefin_item, simplefin_provider: mock, sync: Sync.create!(syncable: @simplefin.simplefin_item))
        .send(:import_account, { id: "ACT-vest", name: "Brokerage", currency: "USD", balance: "0", transactions: listed })
      SimplefinAccount::Transactions::Processor.new(SimplefinAccount.find(@simplefin.id)).process
    end

    def link(provider_account)
      AccountProvider.create!(account: @account, provider: provider_account)
      provider_account
    end
end
