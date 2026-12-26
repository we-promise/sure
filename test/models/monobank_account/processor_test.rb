# frozen_string_literal: true

require "test_helper"

# Links accounts through the connection's own flow and runs its syncs, so the
# balances are the ones the account's chart draws.
class MonobankAccount::ProcessorTest < ActiveSupport::TestCase
  class FakeMonobank
    attr_accessor :accounts, :statement

    def get_client_info = { clientId: "client", accounts: [], jars: [] }
    def get_accounts(client_info: nil) = accounts.map(&:with_indifferent_access)

    def get_statement(account_id:, from:, to: nil)
      statement.select { |line| line[:time].between?(from.to_i, (to || Time.current).to_i) }
    end
  end

  # Net -2,000 since December 1, so a balance of 12,000 today was 14,000 before.
  DECEMBER = { "2026-12-01" => 3_000, "2026-12-10" => -4_000, "2026-12-20" => -1_000 }.freeze

  setup do
    travel_to Time.utc(2026, 12, 26, 12)
    SyncJob.stubs(:perform_later)
    MonobankItem.any_instance.stubs(:sync_later)
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    @family = families(:empty)
    @family.update!(currency: "UAH", timezone: "UTC")
    @item = MonobankItem.create!(family: @family, name: "Monobank", access_token: "mono-balance-token")
    @bank = FakeMonobank.new
    @bank.accounts = [ card(12_000) ]
    @bank.statement = lines(DECEMBER)
    Provider::Monobank.stubs(:new).returns(@bank)
  end

  test "a linked account's history runs back from today's balance" do
    account = link
    sync

    assert_balances({ "2026-11-30" => 14_000, "2026-12-01" => 17_000, "2026-12-10" => 13_000, "2026-12-20" => 12_000, "2026-12-26" => 12_000 }, account)
    assert_equal Date.new(2026, 11, 30), account.balances.minimum(:date)
  end

  test "an account set up from the card has the same history" do
    account = set_up
    sync

    assert_balances({ "2026-11-30" => 14_000, "2026-12-01" => 17_000, "2026-12-26" => 12_000 }, account)
    assert_equal Date.new(2026, 11, 30), account.balances.minimum(:date)
  end

  test "a later sync that reaches further back keeps the history continuous" do
    @item.update!(sync_start_date: Date.new(2023, 5, 1))
    account = link
    sync
    @bank.statement += lines({ "2023-06-01" => 5_000 })
    # As if the syncs in between had walked back this far.
    @item.monobank_accounts.sole.update!(history_synced_from: Time.utc(2023, 6, 20))
    travel_to Time.utc(2026, 12, 27, 12)
    sync

    assert_balances({ "2023-05-31" => 9_000, "2023-06-01" => 14_000, "2024-12-26" => 14_000, "2026-11-30" => 14_000, "2026-12-27" => 12_000 }, account)
    assert_equal [ [ Date.new(2023, 5, 31), 9_000 ] ], account.entries.valuations.pluck(:date, :amount)

    @bank.statement += lines({ "2023-05-25" => 1_000 })
    @item.monobank_accounts.sole.update!(history_synced_from: Time.utc(2023, 6, 20))
    travel_to Time.utc(2026, 12, 28, 12)
    sync

    assert_equal [ [ Date.new(2023, 5, 24), 8_000 ] ], account.entries.valuations.pluck(:date, :amount)
  end

  test "a payment made after a sync does not shift the days before it" do
    account = link
    sync
    @bank.accounts = [ card(11_800) ]
    @bank.statement += lines({ "2026-12-26" => -200 }, hour: 20)
    travel_to Time.utc(2026, 12, 27, 12)
    sync

    assert_balances({ "2026-11-30" => 14_000, "2026-12-20" => 12_000, "2026-12-26" => 11_800, "2026-12-27" => 11_800 }, account)
  end

  test "a card's credit limit stays out of its history" do
    @bank.accounts = [ card(-5_000, credit_limit: 10_000) ]
    @bank.statement = lines({ "2026-12-10" => -6_000 })
    account = link
    sync

    assert_balances({ "2026-12-09" => 1_000, "2026-12-10" => -5_000, "2026-12-26" => -5_000 }, account)
  end

  test "currencies with other minor units keep their history" do
    { 392 => [ "JPY", 1 ], 414 => [ "KWD", 1_000 ] }.each do |code, (currency, divisor)|
      @bank.accounts = [ card(12_000, id: currency, code: code, divisor: divisor) ]
      @bank.statement = lines(DECEMBER, divisor: divisor)
      account = link(currency)
      sync

      assert_equal currency, account.reload.currency
      assert_balances({ "2026-11-30" => 14_000, "2026-12-26" => 12_000 }, account)
    end
  end

  test "a hold counts once it settles, without a jump before that" do
    @bank.statement += lines({ "2026-12-26" => -500 }).map { |line| line.merge(hold: true) }
    account = link
    sync
    assert_balances({ "2026-11-30" => 14_000, "2026-12-01" => 17_000, "2026-12-26" => 12_000 }, account)

    @bank.statement.last[:hold] = false
    travel_to Time.utc(2026, 12, 27, 12)
    sync

    assert_balances({ "2026-11-30" => 14_500, "2026-12-01" => 17_500, "2026-12-26" => 12_000 }, account)
  end

  test "a jar without transactions keeps each day's balance, also once disconnected" do
    @bank.accounts = [ { id: "card", kind: "jar", title: "Holiday", balance: 5_000_000, currencyCode: 980 } ]
    @bank.statement = []
    account = link
    sync
    travel_to Time.utc(2026, 12, 27, 12)
    sync
    assert_balances({ "2026-12-25" => 50_000, "2026-12-26" => 50_000, "2026-12-27" => 50_000 }, account)

    disconnect(account)

    assert_equal 50_000, account.reload.balance
  end

  test "a disconnected card keeps its last balance and its history" do
    account = link
    sync

    disconnect(account)

    assert_equal 12_000, account.reload.balance
    assert_balances({ "2026-11-30" => 14_000, "2026-12-01" => 17_000, "2026-12-10" => 13_000, "2026-12-20" => 12_000 }, account)
  end

  test "an account disconnected after a failed first sync keeps the balance it was set up with" do
    @bank.stubs(:get_statement).raises(Provider::Monobank::Error.new("down", failure_code: :server_error))
    account = set_up
    assert_predicate sync, :failed?

    disconnect(account)

    assert_equal 12_000, account.reload.balance
  end

  test "an account linked before its opening balance was corrected is repaired" do
    account = link
    sync
    account.entries.valuations.sole.update_columns(date: Date.new(2024, 12, 26), amount: 12_000)
    travel_to Time.utc(2026, 12, 27, 12)
    sync

    assert_balances({ "2026-11-30" => 14_000, "2026-12-01" => 17_000, "2026-12-27" => 12_000 }, account)
    assert_equal Date.new(2026, 11, 30), account.balances.minimum(:date)
  end

  test "an account the user made and linked later keeps its opening balance" do
    travel_to Time.utc(2026, 12, 26, 11)
    account = @family.accounts.create!(name: "Card", balance: 12_000, currency: "UAH", accountable: Depository.new)
    Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 12_000, date: Date.new(2024, 12, 26))
    travel_to Time.utc(2026, 12, 26, 12)
    flow.link_existing_account!(account: account, provider_account_id: "card")
    sync

    assert_balances({ "2024-12-26" => 12_000, "2024-12-27" => 14_000, "2026-12-26" => 12_000 }, account)
    assert_equal [ [ Date.new(2024, 12, 26), 12_000 ] ], account.entries.valuations.pluck(:date, :amount)
  end

  test "an opening balance the user sets later stays" do
    account = link
    sync
    travel_to Time.utc(2026, 12, 27, 12)
    assert_predicate account.set_opening_anchor_balance(balance: 9_000, date: Date.new(2026, 11, 1)), :success?
    sync

    assert_balances({ "2026-11-01" => 9_000, "2026-11-30" => 14_000, "2026-12-27" => 12_000 }, account)
  end

  test "an opening balance the user deletes and sets again stays" do
    account = link
    sync
    travel_to Time.utc(2026, 12, 27, 12)
    account.entries.valuations.sole.destroy!
    assert_predicate account.set_opening_anchor_balance(balance: 9_000, date: Date.new(2026, 11, 1)), :success?
    sync

    assert_equal [ [ Date.new(2026, 11, 1), 9_000 ] ], account.entries.valuations.pluck(:date, :amount)
  end

  test "an opening balance the user edits right after linking stays" do
    account = link
    travel_to Time.utc(2026, 12, 26, 12, 0, 5)
    assert_predicate account.set_opening_anchor_balance(balance: 9_000, date: Date.new(2026, 11, 1)), :success?
    sync

    assert_equal [ [ Date.new(2026, 11, 1), 9_000 ] ], account.entries.valuations.pluck(:date, :amount)
  end

  test "an opening balance the user edits while a sync corrects it stays" do
    account = link
    sync
    travel_to Time.utc(2026, 12, 27, 12)

    process_while(account) { account.set_opening_anchor_balance(balance: 9_000, date: Date.new(2026, 11, 1)) }

    assert_equal [ [ Date.new(2026, 11, 1), 9_000 ] ], account.entries.valuations.pluck(:date, :amount)
  end

  test "an opening balance the user deletes while a sync corrects it stays deleted" do
    account = link
    sync

    process_while(account) { account.entries.valuations.sole.destroy! }

    assert_empty account.entries.valuations
  end

  test "a payment that fails to import leaves the opening balance as it was" do
    @item.update!(sync_start_date: Date.new(2026, 11, 1))
    account = link
    sync
    @bank.accounts = [ card(11_800) ]
    @bank.statement += lines({ "2026-12-27" => -200 })
    travel_to Time.utc(2026, 12, 27, 12)
    MonobankEntry::Processor.any_instance.stubs(:process).raises(ArgumentError, "bad line")
    assert_predicate sync, :failed?

    assert_equal [ [ Date.new(2026, 11, 30), 14_000 ] ], account.entries.valuations.pluck(:date, :amount)

    MonobankEntry::Processor.any_instance.unstub(:process)
    @bank.statement += lines({ "2026-11-29" => 1_000 })
    @item.monobank_accounts.sole.update!(history_synced_from: Time.utc(2026, 12, 1))
    assert_predicate sync, :completed?

    assert_equal [ [ Date.new(2026, 11, 28), 13_000 ] ], account.entries.valuations.pluck(:date, :amount)
  end

  # The other tests stop the clock, which would hide a second write of the entry.
  %i[link set_up].each do |way|
    test "with a running clock, the opening balance of an account made through #{way} is Sure's own" do
      travel_back
      @bank.statement = []
      account = send(way)

      2.times do
        sync
        anchor = account.entries.valuations.sole
        assert_equal account.created_at.utc.to_date.prev_day, anchor.date
        assert_equal anchor.created_at, anchor.updated_at
      end
    end
  end

  test "a balance the user recorded on the day of a sync stays, and the days around it are kept" do
    account = link
    sync
    travel_to Time.utc(2026, 12, 27, 12)
    account.create_reconciliation(balance: 12_500, date: Date.current)
    @bank.accounts = [ card(11_800) ]
    @bank.statement += lines({ "2026-12-27" => -200 })
    assert_predicate sync, :completed?

    assert_equal 11_800, account.reload.balance
    assert_balances({ "2026-11-30" => 14_700, "2026-12-01" => 17_700, "2026-12-26" => 12_700, "2026-12-27" => 12_500 }, account)

    @bank.accounts = [ card(11_500) ]
    @bank.statement += lines({ "2026-12-28" => -300 })
    travel_to Time.utc(2026, 12, 28, 12)
    sync

    assert_balances({ "2026-11-30" => 14_700, "2026-12-01" => 17_700, "2026-12-27" => 12_500, "2026-12-28" => 11_500 }, account)
  end

  private
    def flow
      MonobankItem::AccountFlow.new(family: @family, item: MonobankItem.find(@item.id))
    end

    def link(id = "card")
      flow.link_new_accounts!(account_ids: [ id ], accountable_type: "Depository").created_accounts.sole
    end

    def set_up
      flow.import_accounts_from_api
      flow.complete_setup!(account_types: { @item.monobank_accounts.sole.id => "Depository" }, account_subtypes: {}).created_accounts.sole
    end

    def sync
      MonobankItem.find(@item.id).syncs.create!.tap(&:perform).tap do |item_sync|
        item_sync.children.reload.each(&:perform)
      end.reload
    end

    # Processes a changed balance, and runs the block between reading the entries
    # and saving the opening balance.
    def process_while(account, &edit)
      cache = Balance::SyncCache.new(Account.find(account.id), report_missing_rates: false)
      entries = cache.entries
      cache.define_singleton_method(:entries) { edit.call && entries }
      Balance::SyncCache.stubs(:new).returns(cache)
      @item.monobank_accounts.sole.update!(current_balance: 11_800)
      MonobankAccount::Processor.new(@item.monobank_accounts.sole).process
    end

    # Disconnects as deleting the connection does, then syncs as the nightly family sync does.
    def disconnect(account)
      MonobankItem.find(@item.id).unlink_all!
      Account.find(account.id).syncs.create!.perform
    end

    def card(balance, id: "card", code: 980, divisor: 100, credit_limit: 0)
      { id: id, kind: "card", type: "black", balance: (balance + credit_limit) * divisor, creditLimit: credit_limit * divisor, currencyCode: code }
    end

    def lines(amounts, hour: 9, divisor: 100)
      amounts.map do |date, amount|
        { id: "#{date}-#{hour}-#{divisor}", time: Time.utc(*date.split("-").map(&:to_i), hour).to_i, description: "Line", amount: amount * divisor, hold: false }
      end
    end

    def assert_balances(expected, account)
      actual = account.balances.where(date: expected.keys).order(:date).to_h { |balance| [ balance.date.iso8601, balance.end_balance ] }
      assert_equal expected, actual
    end
end
