require "test_helper"

class LunchflowItem::ImporterDroppedPendingTest < ActiveSupport::TestCase
  setup do
    Rails.configuration.x.lunchflow.stubs(:include_pending).returns(true)
    @account = Account.create!(family: families(:dylan_family), name: "Checking", currency: "USD", balance: 0, accountable: Depository.new(subtype: "checking"))
    @item = LunchflowItem.create!(family: @account.family, name: "Lunchflow", api_key: "key")
    @lunchflow_account = @item.lunchflow_accounts.create!(name: "Checking", account_id: "checking", currency: "USD")
    AccountProvider.create!(account: @account, provider: @lunchflow_account)
  end

  test "a pending charge that books under a new id isn't added again" do
    sync(row("pending", pending: true))

    3.times do
      sync(row("booked"))
      assert_equal [ "lunchflow_booked" ], @account.entries.reload.pluck(:external_id)
    end
  end

  test "a pending row goes once the bank leaves it out, and a booked row stays" do
    without_id = row("", pending: true, merchant: "Cafe")
    hold = row("", merchant: "474836xxxxxx6879")
    sync(row("old"), row("pending", pending: true), row("listed", pending: true), without_id, hold)
    sync(row("booked"), row("listed", pending: true))

    assert_equal %w[booked listed old], stored_ids
  end

  test "a pending row older than the request stays" do
    sync(row("pending", pending: true, days_ago: 10))
    sync(row("booked"))

    assert_equal %w[booked pending], stored_ids
  end

  test "a pending row without a date stays" do
    sync(row("pending", pending: true).merge("date" => nil))
    sync(row("booked"))

    assert_equal %w[booked pending], stored_ids
  end

  private
    def row(id, pending: false, days_ago: 2, merchant: "Store")
      { "id" => id, "amount" => -50, "currency" => "USD", "date" => days_ago.days.ago.to_date.to_s, "merchant" => merchant, "description" => merchant, "isPending" => pending }
    end

    def sync(*rows)
      result = LunchflowItem::Importer.new(@item, lunchflow_provider: stub(get_account_transactions: { transactions: rows }))
        .send(:fetch_and_store_transactions, @lunchflow_account.reload)
      assert result[:success], result[:error]
      LunchflowAccount::Transactions::Processor.new(LunchflowAccount.find(@lunchflow_account.id)).process
    end

    def stored_ids
      @lunchflow_account.reload.raw_transactions_payload.pluck("id").sort
    end
end
