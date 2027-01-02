require "test_helper"

class Account::SyncerTest < ActiveSupport::TestCase
  test "post-sync auto matches only transfers touching the synced account" do
    account = accounts(:depository)

    account.family.expects(:auto_match_transfers!).with(account: account, on_or_after: nil).once

    Account::Syncer.new(account).perform_post_sync
  end

  test "post-sync matches transfers from the start of the sync's window" do
    account = accounts(:depository)
    sync = account.syncs.create!(window_start_date: Date.new(2026, 3, 10))

    account.family.expects(:auto_match_transfers!).with(account: account, on_or_after: Date.new(2026, 3, 10)).once

    account.perform_post_sync(sync)
  end

  test "a finished sync hands its window to the transfer matching" do
    account = accounts(:depository)
    sync = account.syncs.create!(window_start_date: Date.new(2026, 3, 10))
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    Balance::Materializer.any_instance.stubs(:materialize_balances)

    Family.any_instance.expects(:auto_match_transfers!).with(account: account, on_or_after: Date.new(2026, 3, 10)).once

    sync.perform
  end

  test "post-sync leaves transfer matching to the family sync it runs in" do
    account = accounts(:depository)
    family_sync = account.family.syncs.create!(status: "syncing")
    sync = account.syncs.create!(parent: family_sync)

    account.family.expects(:auto_match_transfers!).never

    account.perform_post_sync(sync)
  end

  test "post-sync leaves transfer matching to a family sync that reached it through a connection" do
    account = accounts(:connected)
    family_sync = account.family.syncs.create!(status: "syncing")
    connection_sync = plaid_items(:one).syncs.create!(parent: family_sync, status: "syncing")
    sync = account.syncs.create!(parent: connection_sync)

    account.family.expects(:auto_match_transfers!).never

    account.perform_post_sync(sync)
  end

  test "post-sync matches transfers in a connection sync outside a family sync" do
    account = accounts(:connected)
    connection_sync = plaid_items(:one).syncs.create!(status: "syncing")
    sync = account.syncs.create!(parent: connection_sync)

    account.family.expects(:auto_match_transfers!).with(account: account, on_or_after: nil).once

    account.perform_post_sync(sync)
  end

  test "post-sync matches transfers when the family sync was cancelled" do
    account = accounts(:depository)
    family_sync = account.family.syncs.create!(status: "syncing", cancel_requested_at: Time.current)
    sync = account.syncs.create!(parent: family_sync)

    account.family.expects(:auto_match_transfers!).with(account: account, on_or_after: nil).once

    account.perform_post_sync(sync)
  end

  test "post-sync matches transfers when the family sync has already ended" do
    account = accounts(:depository)

    %w[completed failed stale].each do |status|
      family_sync = account.family.syncs.create!(status: status)
      sync = account.syncs.create!(parent: family_sync)

      account.family.expects(:auto_match_transfers!).with(account: account, on_or_after: nil).once

      account.perform_post_sync(sync)
    end
  end

  test "a cost basis method changed while the sync ran starts another sync once it completes" do
    account = accounts(:investment)
    sync = account.syncs.create!
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    Balance::Materializer.any_instance.stubs(:materialize_balances).with do
      # The form saves the new method while this run is calculating.
      Account.where(id: account.id).update_all(cost_basis_method: "fifo")
      true
    end

    assert_difference -> { account.syncs.count }, 1 do
      sync.perform
    end

    assert sync.reload.completed?
    assert account.syncs.where.not(id: sync.id).sole.pending?
  end

  # Post-sync runs after a failed sync too. The method change is restated by
  # the next sync that completes, so a failure must not queue one: each
  # failure would otherwise queue another.
  test "a failed sync after a cost basis method change starts no further sync" do
    account = accounts(:investment)
    account.syncs.create!(status: "completed", completed_at: 1.hour.ago, data: { "cost_basis_method" => "average" })
    Account.where(id: account.id).update_all(cost_basis_method: "fifo")
    sync = account.syncs.create!
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    Balance::Materializer.any_instance.stubs(:materialize_balances).raises(StandardError, "provider down")

    assert_no_difference -> { account.syncs.count } do
      sync.perform
    end

    assert sync.reload.failed?
  end

  test "an unchanged cost basis method starts no further sync" do
    account = accounts(:investment)
    sync = account.syncs.create!
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    Balance::Materializer.any_instance.stubs(:materialize_balances)

    assert_no_difference -> { account.syncs.count } do
      sync.perform
    end

    assert sync.reload.completed?
  end

  test "applies IBKR historical balance overrides after materialization" do
    family = families(:empty)
    account = family.accounts.create!(
      name: "IBKR Brokerage",
      balance: 0,
      cash_balance: 0,
      currency: "CHF",
      accountable: Investment.new(subtype: "brokerage")
    )
    ibkr_account = family.ibkr_items.create!(
      name: "IBKR",
      query_id: "QUERY123",
      token: "TOKEN123"
    ).ibkr_accounts.create!(
      name: "Main",
      ibkr_account_id: "U1234567",
      currency: "CHF"
    )
    ibkr_account.ensure_account_provider!(account)

    Account::MarketDataImporter.any_instance.expects(:import_all).once
    Balance::Materializer.any_instance.expects(:materialize_balances).once
    IbkrAccount::HistoricalBalancesSync.any_instance.expects(:sync!).once

    Account::Syncer.new(account).perform_sync(account.syncs.create!)
  end

  test "records invalid price currency warnings while still materializing balances" do
    account = accounts(:depository)
    sync = syncs(:account)
    importer = mock("market data importer")
    Account::MarketDataImporter.expects(:new).with(account).returns(importer)
    importer.expects(:import_all)
    importer.expects(:invalid_price_currency_count).returns(1)
    Balance::Materializer.any_instance.expects(:materialize_balances).once

    Account::Syncer.new(account).perform_sync(sync)

    assert_equal 1, sync.reload.sync_stats["invalid_price_currency_count"]
    assert sync.completed?
  end

  # A provider that dates its holdings itself, but anchors the balance on the
  # day of the sync, leaves the two a day apart and the gap reads as cash.
  # Nothing fails, so the sync is the one place it can be seen.
  test "warns once when the balance anchor is dated away from the newest provider holding" do
    account, account_provider = linked_investment_account
    account.set_current_balance(1000, date: Date.current, schedule_sync: false)
    provider_holding(account, account_provider, date: Date.current - 1)

    assert_difference "DebugLogEntry.count", 1 do
      run_sync(account)
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "provider_sync", entry.category
    assert_equal "warn", entry.level
    assert_equal "Account::Syncer", entry.source
    assert_equal "ibkr", entry.provider_key
    assert_equal account, entry.account
    assert_equal account_provider, entry.account_provider
    assert_equal Date.current.to_s, entry.metadata["anchor_date"]
    assert_equal (Date.current - 1).to_s, entry.metadata["holdings_date"]
    assert_equal 1, entry.metadata["gap_days"]
    assert_match(/1 day\(s\) after/, entry.message)

    # The next day both dates have moved on and the gap has not: the shift is
    # already on record, whatever the dates now read.
    account.set_current_balance(1000, date: Date.current + 1, schedule_sync: false)
    provider_holding(account, account_provider, date: Date.current)
    assert_no_difference "DebugLogEntry.count" do
      run_sync(Account.find(account.id))
    end

    # A different gap is a new finding.
    account.set_current_balance(1000, date: Date.current + 3, schedule_sync: false)
    assert_difference "DebugLogEntry.count", 1 do
      run_sync(Account.find(account.id))
    end
    assert_equal 3, DebugLogEntry.order(:created_at).last.metadata["gap_days"]
  end

  # A gap that closes and later returns is a new finding, not one already on
  # record; the closing itself is noted at info level.
  test "notes the dates lining up again, and warns when the same gap returns" do
    account, account_provider = linked_investment_account
    provider_holding(account, account_provider, date: Date.current - 1)

    account.set_current_balance(1000, date: Date.current, schedule_sync: false)
    assert_difference "DebugLogEntry.where(level: \"warn\").count", 1 do
      run_sync(Account.find(account.id))
    end

    # Aligned, as the next sync would leave it: holdings catch up with the
    # anchor. One info entry, then nothing while it stays aligned.
    account.holdings.create!(security: securities(:msft), qty: 1, price: 10, amount: 10, currency: "CHF",
                             date: Date.current, account_provider_id: account_provider.id)
    assert_difference "DebugLogEntry.where(level: \"info\").count", 1 do
      run_sync(Account.find(account.id))
    end
    assert_no_difference "DebugLogEntry.count" do
      run_sync(Account.find(account.id))
    end

    # The same one-day gap again, a day later.
    account.set_current_balance(1000, date: Date.current + 1, schedule_sync: false)
    assert_difference "DebugLogEntry.where(level: \"warn\").count", 1 do
      run_sync(Account.find(account.id))
    end
    assert_equal 1, DebugLogEntry.order(:created_at).last.metadata["gap_days"]
  end

  test "stays quiet when the anchor and the newest provider holding share a date" do
    account, account_provider = linked_investment_account
    account.set_current_balance(1000, date: Date.current - 1, schedule_sync: false)
    provider_holding(account, account_provider, date: Date.current - 1)

    assert_no_difference "DebugLogEntry.count" do
      run_sync(account)
    end
  end

  test "stays quiet without provider-dated holdings or without an anchor" do
    account, account_provider = linked_investment_account

    # An anchor and only materialized holdings, which carry no provider.
    account.set_current_balance(1000, date: Date.current, schedule_sync: false)
    account.holdings.create!(security: securities(:aapl), qty: 1, price: 10, amount: 10, currency: "CHF", date: Date.current - 1)
    assert_no_difference "DebugLogEntry.count" do
      run_sync(account)
    end

    # Provider holdings and no anchor yet.
    unanchored, unanchored_provider = linked_investment_account
    provider_holding(unanchored, unanchored_provider, date: Date.current - 1)
    assert_no_difference "DebugLogEntry.count" do
      run_sync(unanchored)
    end
  end


  # End to end through the syncer: a linked account whose provider sends no
  # holdings gets its positions from its trades (#4302).
  test "perform_sync on a linked account without a provider snapshot materializes trades" do
    account, security = linked_account_with_trade(families(:empty))
    # The price moves after the provider's balance date, so a balance
    # recomputed from the position would no longer be the provider's.
    Security::Price.find_by!(security: security, date: Date.current).update!(price: 210)
    Account::MarketDataImporter.any_instance.stubs(:import_all)

    Account::Syncer.new(account).perform_sync(account.syncs.create!)

    account.reload
    assert_equal 2, account.current_holdings.find_by!(security: security).qty
    assert_equal 10_000 - 2 * 200, account.cash_balance
    assert_equal 10_000, account.balance
  end

  private
    def linked_investment_account
      family = families(:empty)
      account = family.accounts.create!(
        name: "IBKR Brokerage",
        balance: 0,
        cash_balance: 0,
        currency: "CHF",
        accountable: Investment.new(subtype: "brokerage")
      )
      ibkr_account = family.ibkr_items.create!(name: "IBKR", query_id: "QUERY123", token: "TOKEN123")
        .ibkr_accounts.create!(name: "Main", ibkr_account_id: "U1234567", currency: "CHF")
      ibkr_account.ensure_account_provider!(account)
      [ account, account.account_providers.first ]
    end

    def provider_holding(account, account_provider, date:)
      account.holdings.create!(
        security: securities(:aapl), qty: 1, price: 10, amount: 10, currency: "CHF",
        date: date, account_provider_id: account_provider.id
      )
    end

    def run_sync(account)
      Account::MarketDataImporter.any_instance.stubs(:import_all)
      Balance::Materializer.any_instance.stubs(:materialize_balances)
      IbkrAccount::HistoricalBalancesSync.any_instance.stubs(:sync!)
      Account::Syncer.new(account).perform_sync(account.syncs.create!)
    end

    # A linked account whose provider sends no holdings, holding 2 shares
    # bought five days ago at 200.
    def linked_account_with_trade(family)
      account = family.accounts.create!(
        name: "Linked brokerage", balance: 10_000, cash_balance: 10_000, currency: "USD", accountable: Investment.new
      )
      item = family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      account.account_providers.create!(provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
      security = Security.create!(ticker: "TRDX", name: "Traded")
      (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 200) }
      account.entries.create!(
        name: "Buy", date: 5.days.ago.to_date, amount: 400, currency: "USD",
        entryable: Trade.new(qty: 2, price: 200, security: security, currency: "USD", investment_activity_label: "Buy")
      )
      account.entries.create!(
        name: "Balance", date: 1.day.ago.to_date, amount: 10_000, currency: "USD",
        entryable: Valuation.new(kind: "current_anchor")
      )
      account.auto_share_with_family!
      [ account, security ]
    end
end
