# frozen_string_literal: true

require "test_helper"

class OpenBankingIoItem::ImporterTest < ActiveSupport::TestCase
  include OpenBankingIoConnection

  setup do
    @item = create_open_banking_io_item
    @provider = mock("open-banking.io client")
  end

  test "a new connection finds its accounts without asking the banks for anything" do
    @provider.expects(:refresh).never
    @provider.stubs(:get_accounts).returns([ open_banking_io_account_data("a1"), open_banking_io_account_data("a2") ])
    @provider.expects(:get_transactions).never

    result = import

    assert result[:success]
    assert_equal %w[a1 a2], @item.open_banking_io_accounts.pluck(:account_id).sort
  end

  test "refreshes the linked accounts, then stores what was fetched" do
    linked = link_open_banking_io_account(@item, "a1")
    link_open_banking_io_account(@item, "hidden").account.disable!
    @item.open_banking_io_accounts.create!(account_id: "a2", name: "Unlinked", currency: "DKK")
    order = sequence("import")
    @provider.expects(:refresh).with([ "a1" ]).returns([]).in_sequence(order)
    @provider.expects(:get_accounts).returns([ open_banking_io_account_data("a1"), open_banking_io_account_data("a2") ]).in_sequence(order)
    @provider.expects(:get_transactions).with("a1", from: nil).returns([ open_banking_io_transaction("t1") ]).in_sequence(order)

    result = import

    assert_equal({ success: true, accounts_failed: 0, transactions_failed: 0, accounts_missing: 0, reconnect_needed: 0, refresh_failed: 0, payment_required: false }, result)
    assert_equal [ "t1" ], linked.reload.raw_transactions_payload.pluck("id")
  end

  test "each account continues from its own newest import" do
    travel_to Date.new(2026, 12, 1) do
      @item.update!(sync_start_date: Date.new(2026, 1, 1))
      add_entry(link_open_banking_io_account(@item, "current"), Date.new(2026, 11, 30))
      add_entry(link_open_banking_io_account(@item, "was-disconnected"), Date.new(2026, 6, 30))
      add_entry(link_open_banking_io_account(@item, "future-dated"), Date.new(2027, 2, 1))
      add_entry(link_open_banking_io_account(@item, "near-start"), Date.new(2026, 1, 20))
      link_open_banking_io_account(@item, "new")

      assert_equal(
        { "current" => Date.new(2026, 9, 1), "was-disconnected" => Date.new(2026, 4, 1), "future-dated" => Date.new(2026, 9, 2),
          "near-start" => Date.new(2026, 1, 1), "new" => Date.new(2026, 1, 1) },
        requested_start_dates
      )
    end
  end

  test "entries from elsewhere on a linked account do not shorten its first import" do
    linked = link_open_banking_io_account(@item, "a1")
    linked.account.entries.create!(date: Date.current, name: "Manual", amount: 1, currency: "DKK", entryable: Transaction.new)

    assert_equal({ "a1" => nil }, requested_start_dates)
  end

  test "one account's failure leaves the others imported" do
    link_open_banking_io_account(@item, "a1")
    other = link_open_banking_io_account(@item, "a2")
    stub_accounts("a1", "a2")
    @provider.stubs(:get_transactions).with("a1", from: nil).raises(Provider::OpenBankingIo::Error.new("down", :server_error))
    @provider.stubs(:get_transactions).with("a2", from: nil).returns([ open_banking_io_transaction("t2") ])

    result = import

    assert_equal [ false, 1 ], result.values_at(:success, :transactions_failed)
    assert_equal [ "t2" ], other.reload.raw_transactions_payload.pluck("id")
  end

  test "tells what is wrong with each linked account, and still imports what is there" do
    accounts = %w[fine expired refused down gone].index_with { |id| link_open_banking_io_account(@item, id) }
    @provider.stubs(:refresh).returns([ { "accountId" => "refused", "reason" => "reconnect_needed" }, { "accountId" => "down", "reason" => "bank_error" } ])
    @provider.stubs(:get_accounts).returns([
      open_banking_io_account_data("fine"), open_banking_io_account_data("expired", needs_reconnect: true), open_banking_io_account_data("refused"),
      open_banking_io_account_data("down"), open_banking_io_account_data("unlinked", needs_reconnect: true)
    ])
    @provider.stubs(:get_transactions).returns([ open_banking_io_transaction("t1") ])
    @provider.expects(:get_transactions).with("gone", anything).never

    assert_equal [ true, 2, 1, 1 ], import.values_at(:success, :reconnect_needed, :refresh_failed, :accounts_missing)
    assert_equal [ [ "t1" ] ], accounts.except("gone").values.map { |account| account.reload.raw_transactions_payload.pluck("id") }.uniq
  end

  test "stored data is still imported when nothing can be refreshed" do
    linked = link_open_banking_io_account(@item, "a1")
    stub_accounts("a1")
    @provider.stubs(:get_transactions).returns([ open_banking_io_transaction("t1") ])

    {
      Provider::OpenBankingIo::TemporaryError.new("timed out", :network_error) => [ true, 1, false ],
      Provider::OpenBankingIo::PaymentRequiredError.new("HTTP 402", :payment_required) => [ true, 0, true ]
    }.each do |error, expected|
      linked.update!(raw_transactions_payload: nil)
      @provider.stubs(:refresh).raises(error)

      assert_equal expected, import.values_at(:success, :refresh_failed, :payment_required)
      assert_equal [ "t1" ], linked.reload.raw_transactions_payload.pluck("id")
    end
  end

  test "stops asking once open-banking.io cannot be reached or keeps saying too many requests" do
    3.times { |index| link_open_banking_io_account(@item, "a#{index}") }
    stub_accounts("a0", "a1", "a2")

    %i[network_error rate_limited].each do |error_type|
      @provider.expects(:get_transactions).once.raises(Provider::OpenBankingIo::TemporaryError.new("no answer", error_type))

      assert_equal 3, import[:transactions_failed], error_type
    end
  end

  test "an account linked in place of another gets its whole history" do
    right = @item.open_banking_io_accounts.create!(account_id: "right", name: "Right", currency: "DKK")
    travel 1.minute
    wrong = link_open_banking_io_account(@item, "wrong")
    add_entry(wrong, Date.current)
    account = wrong.account
    wrong.account_provider.destroy!
    travel 1.minute
    AccountProvider.create!(account: account, provider: right)

    assert_equal({ "right" => nil }, requested_start_dates)
  end

  test "asks the banks in a new order each time" do
    ids = Array.new(8) { |index| link_open_banking_io_account(@item, "a#{index}").account_id }
    @provider.stubs(:get_accounts).returns([])
    orders = []
    @provider.stubs(:refresh).with { |asked| orders << asked }.returns([])

    3.times { import }

    assert_equal [ ids ], orders.map(&:sort).uniq
    assert_operator orders.uniq.size, :>, 1
  end

  test "rejected credentials ask for new ones until they work again" do
    link_open_banking_io_account(@item, "a1")
    rejected = Provider::OpenBankingIo::AuthenticationError.new("HTTP 401", :unauthorized)

    %i[refresh get_accounts get_transactions].each do |call|
      stub_accounts("a1")
      @provider.stubs(:get_transactions).returns([])
      import
      assert @item.reload.good?

      @provider.stubs(call).raises(rejected)
      assert_raises(Provider::OpenBankingIo::AuthenticationError) { import }
      assert @item.reload.requires_update?, call
    end
  end

  private
    def import
      OpenBankingIoItem::Importer.new(@item, open_banking_io_provider: @provider).import
    end

    def stub_accounts(*ids)
      @provider.stubs(:refresh).returns([])
      @provider.stubs(:get_accounts).returns(ids.map { |id| open_banking_io_account_data(id) })
    end

    def requested_start_dates
      stub_accounts(*@item.open_banking_io_accounts.pluck(:account_id))
      requested = {}
      @provider.stubs(:get_transactions).with { |id, from:| requested[id] = from; true }.returns([])
      import
      requested
    end

    def add_entry(provider_account, date)
      provider_account.account.entries.create!(date: date, name: "Imported", amount: 1, currency: "DKK", source: "open_banking_io",
                                               external_id: SecureRandom.uuid, entryable: Transaction.new)
    end
end
