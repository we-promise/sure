# frozen_string_literal: true

require "test_helper"

class KrakenAccount::LegacySecurityReconcilerTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "USD")
    @item = KrakenItem.create!(family: @family, name: "Kraken", api_key: "k", api_secret: "s")
    @kraken_account = @item.kraken_accounts.create!(
      name: "Kraken", account_id: "combined", account_type: "combined", currency: "USD", current_balance: 0
    )
    @account = Account.create!(
      family: @family, name: "Kraken", balance: 0, currency: "USD", accountable: Crypto.create!(subtype: "exchange")
    )
    @provider = AccountProvider.create!(account: @account, provider: @kraken_account)

    mic = KrakenAccount::SecurityResolver::EXCHANGE_MIC
    @xno = Security.create!(ticker: "CRYPTO:XNO", name: "XNO", exchange_operating_mic: mic)
    @nano = Security.create!(ticker: "CRYPTO:NANO", name: "NANO", exchange_operating_mic: mic)
  end

  test "moves the account's Kraken trades from CRYPTO:NANO to CRYPTO:XNO" do
    kraken_buy = trade_entry(@account, @nano, "kraken_trade_old", source: "kraken")
    manual_buy = trade_entry(@account, @nano, "manual_buy", source: nil)
    other = Account.create!(family: @family, name: "Other", balance: 0, currency: "USD",
                            accountable: Crypto.create!(subtype: "exchange"))
    other_buy = trade_entry(other, @nano, "kraken_trade_other", source: "kraken")

    reconcile

    assert_equal @xno.id, kraken_buy.entryable.reload.security_id
    assert_equal @nano.id, manual_buy.entryable.reload.security_id
    assert_equal @nano.id, other_buy.entryable.reload.security_id
  end

  # Snapshots of the same day under both securities: the day must not count
  # the coin twice.
  test "drops a same-day legacy snapshot that has a canonical one beside it" do
    today = Date.current
    legacy = snapshot(@nano, today, "kraken_NANO_spot_#{today}")
    current = snapshot(@xno, today, "kraken_XNO_spot_#{today}")

    reconcile

    assert_not Holding.exists?(legacy.id)
    assert Holding.exists?(current.id)
    assert_equal 1, @account.holdings.where(date: today).count
  end

  # Today's sync then finds the moved snapshot by its new id and updates it,
  # instead of writing a second row for the day.
  test "a sync after the move keeps one snapshot for today" do
    today = Date.current
    snapshot(@nano, today, "kraken_NANO_spot_#{today}")
    @kraken_account.update!(raw_payload: { "assets" => [
      { "symbol" => "XNO", "price_symbol" => "XNO", "balance" => "12", "price_usd" => "0.8", "source" => "spot" }
    ] })

    reconcile
    KrakenAccount::HoldingsProcessor.new(@kraken_account.reload).process

    today_rows = @account.holdings.where(date: today)
    assert_equal 1, today_rows.count
    assert_equal @xno.id, today_rows.first.security_id
    assert_equal 12, today_rows.first.qty.to_i
  end

  test "moves an earlier legacy snapshot to the canonical security" do
    day = Date.current - 3
    old = snapshot(@nano, day, "kraken_NANO_spot_#{day}")

    reconcile

    old.reload
    assert_equal @xno.id, old.security_id
    assert_equal "kraken_XNO_spot_#{day}", old.external_id
  end

  # Moving the snapshot must not make it look newer than a trade made later
  # that day, or the processor never drops it.
  test "a moved past snapshot is still dropped when a later trade overtook it" do
    yesterday = Date.current - 1
    traded_at = yesterday.in_time_zone + 15.hours
    old = snapshot(@nano, yesterday, "kraken_NANO_spot_#{yesterday}")
    old.update_columns(updated_at: yesterday.in_time_zone + 2.hours)
    @account.entries.create!(
      date: yesterday, name: "Buy NANO", amount: 8, currency: "USD", external_id: "kraken_trade_late", source: "kraken",
      entryable: Trade.new(security: @nano, qty: 10, price: 0.8, currency: "USD")
    )
    @kraken_account.update!(raw_transactions_payload: { "trades" => { "late" => { "time" => traded_at.to_f } } })

    reconcile
    KrakenAccount::HoldingsProcessor.new(@kraken_account.reload).discard_overtaken_snapshots

    assert_not Holding.exists?(old.id)
  end

  # A remap is the user's: the row keeps its security, and only the provider's
  # side moves, so the next sync finds this row instead of adding a second one.
  test "a security-locked snapshot keeps its security and moves its provider identity" do
    day = Date.current - 3
    chosen = Security.create!(ticker: "CRYPTO:MYNANO", name: "My Nano", exchange_operating_mic: KrakenAccount::SecurityResolver::EXCHANGE_MIC)
    locked = snapshot(@nano, day, "kraken_NANO_spot_#{day}")
    locked.update_columns(security_id: chosen.id, provider_security_id: @nano.id, security_locked: true)

    reconcile

    locked.reload
    assert_equal chosen.id, locked.security_id
    assert_equal @xno.id, locked.provider_security_id
    assert_equal "kraken_XNO_spot_#{day}", locked.external_id
  end

  # 10 NANO with a locked basis of $0.60, synced again the same day at $0.80:
  # one row worth $8, not that row plus a second XNO one ($16).
  test "a cost-basis-locked snapshot moves and two same-day syncs keep one row" do
    today = Date.current
    locked = snapshot(@nano, today, "kraken_NANO_spot_#{today}")
    locked.update_columns(cost_basis: 6, cost_basis_locked: true)
    xno_payload(10)

    2.times do
      reconcile
      KrakenAccount::HoldingsProcessor.new(@kraken_account.reload).process
    end

    rows = @account.holdings.where(date: today)
    assert_equal 1, rows.count
    assert_equal locked.id, rows.first.id
    assert_equal @xno.id, rows.first.security_id
    assert_equal 8, rows.first.amount.to_i
    assert_equal 6, rows.first.cost_basis.to_i
    assert rows.first.cost_basis_locked?
  end

  test "the next day's sync carries on from the moved snapshot" do
    today = Date.current
    locked = snapshot(@nano, today, "kraken_NANO_spot_#{today}")
    locked.update_columns(cost_basis: 6, cost_basis_locked: true)
    xno_payload(10)
    reconcile

    travel_to(today + 1.day) do
      KrakenAccount::HoldingsProcessor.new(@kraken_account.reload).process
    end

    assert_equal 1, @account.holdings.where(date: today).count
    next_day = @account.holdings.where(date: today + 1)
    assert_equal 1, next_day.count
    assert_equal @xno.id, next_day.first.security_id
    assert_equal 0, @account.holdings.where(security_id: @nano.id).count
  end

  # The day's canonical row was written by the user (or another provider), so
  # it is not Kraken's to replace: both rows stay.
  test "keeps a legacy snapshot when the same-day canonical row is not Kraken's" do
    today = Date.current
    legacy = snapshot(@nano, today, "kraken_NANO_spot_#{today}")
    manual = @account.holdings.create!(security: @xno, qty: 3, amount: 2, currency: "USD", date: today, price: 0.8)

    reconcile

    assert_equal @nano.id, legacy.reload.security_id
    assert_equal "kraken_NANO_spot_#{today}", legacy.external_id
    assert Holding.exists?(manual.id)
  end

  test "keeps the user's locked legacy row over a plain same-day Kraken reading" do
    today = Date.current
    locked = snapshot(@nano, today, "kraken_NANO_spot_#{today}")
    locked.update_columns(cost_basis: 6, cost_basis_locked: true)
    fresh = snapshot(@xno, today, "kraken_XNO_spot_#{today}")

    reconcile

    assert_not Holding.exists?(fresh.id)
    locked.reload
    assert_equal @xno.id, locked.security_id
    assert_equal "kraken_XNO_spot_#{today}", locked.external_id
    assert_equal 6, locked.cost_basis.to_i
  end

  # The batch was read before the user remapped the row: the row is read again
  # under a lock, and the remap is kept.
  test "rechecks a snapshot the user changed after it was selected" do
    day = Date.current - 3
    chosen = Security.create!(ticker: "CRYPTO:MYNANO", name: "My Nano", exchange_operating_mic: KrakenAccount::SecurityResolver::EXCHANGE_MIC)
    row = snapshot(@nano, day, "kraken_NANO_spot_#{day}")
    stale = Holding.find(row.id)
    Holding.where(id: row.id).update_all(security_id: chosen.id, provider_security_id: @nano.id, security_locked: true)
    batch = Object.new
    batch.define_singleton_method(:find_each) { |&block| block.call(stale) }
    KrakenAccount::LegacySecurityReconciler.any_instance.stubs(:snapshot_holdings).returns(batch)

    reconcile

    row.reload
    assert_equal chosen.id, row.security_id
    assert_equal "kraken_XNO_spot_#{day}", row.external_id
  end

  # Unlinked between the batch and the lock: the row is no longer Kraken's.
  test "leaves a snapshot that was unlinked after it was selected" do
    day = Date.current - 3
    row = snapshot(@nano, day, "kraken_NANO_spot_#{day}")
    stale = Holding.find(row.id)
    Holding.where(id: row.id).update_all(account_provider_id: nil)
    batch = Object.new
    batch.define_singleton_method(:find_each) { |&block| block.call(stale) }
    KrakenAccount::LegacySecurityReconciler.any_instance.stubs(:snapshot_holdings).returns(batch)

    reconcile

    row.reload
    assert_equal @nano.id, row.security_id
    assert_equal "kraken_NANO_spot_#{day}", row.external_id
  end

  # Past days are not imported again, so the newer reading of the two rows is
  # the one that has to survive, under the user's locked basis.
  test "a locked past snapshot takes the newer reading of the row it replaces" do
    day = Date.current - 3
    locked = snapshot(@nano, day, "kraken_NANO_spot_#{day}")
    locked.update_columns(cost_basis: 6, cost_basis_locked: true, updated_at: day.in_time_zone + 1.hour)
    newer = snapshot(@xno, day, "kraken_XNO_spot_#{day}")
    newer.update_columns(qty: 12, amount: 9.6, updated_at: day.in_time_zone + 20.hours)

    reconcile

    assert_not Holding.exists?(newer.id)
    locked.reload
    assert_equal @xno.id, locked.security_id
    assert_equal 12, locked.qty.to_i
    assert_equal BigDecimal("9.6"), locked.amount
    assert_equal 6, locked.cost_basis.to_i
    assert locked.cost_basis_locked?
    assert_equal (day.in_time_zone + 20.hours).to_i, locked.updated_at.to_i
  end

  # The day's XNO row is the user's (3 XNO). Today's import must not claim it
  # and write Kraken's 10 over it while the Kraken row stays on CRYPTO:NANO.
  test "today's import skips a position whose canonical row belongs to another source" do
    today = Date.current
    legacy = snapshot(@nano, today, "kraken_NANO_spot_#{today}")
    manual = @account.holdings.create!(security: @xno, qty: 3, amount: 2.4, currency: "USD", date: today, price: 0.8)
    xno_payload(10)

    kept = reconcile
    KrakenAccount::HoldingsProcessor.new(@kraken_account.reload, skip_positions: kept).process

    assert_equal [ [ @xno.id, today ] ], kept
    assert_equal 3, manual.reload.qty.to_i
    assert_nil manual.account_provider_id
    assert_equal @nano.id, legacy.reload.security_id
  end

  # Another Kraken coin the user remapped to XNO is not this position: the
  # NANO snapshot of that day must not be dropped as its duplicate.
  test "keeps a past NANO snapshot when the same-day XNO row is another Kraken coin remapped there" do
    day = Date.current - 2
    legacy = snapshot(@nano, day, "kraken_NANO_spot_#{day}")
    remapped = remapped_dot_row(day)

    kept = reconcile

    assert Holding.exists?(legacy.id)
    assert_equal @nano.id, legacy.reload.security_id
    assert_equal "kraken_NANO_spot_#{day}", legacy.external_id
    assert_equal 4, remapped.reload.qty.to_i
    assert_equal "kraken_DOT_spot_#{day}", remapped.external_id
    assert_equal [ [ @xno.id, day ] ], kept
  end

  # The NANO snapshot is from yesterday, so nothing collides today and the
  # reconciler hands back no position; the import itself must not adopt it.
  test "today's import leaves a manual XNO row alone when the last NANO snapshot is older" do
    today = Date.current
    snapshot(@nano, today - 1, "kraken_NANO_spot_#{today - 1}")
    manual = @account.holdings.create!(security: @xno, qty: 3, amount: 2.4, currency: "USD", date: today, price: 0.8)
    xno_payload(10)

    kept = reconcile
    KrakenAccount::HoldingsProcessor.new(@kraken_account.reload, skip_positions: kept).process

    assert_empty kept
    manual.reload
    assert_equal 3, manual.qty.to_i
    assert_nil manual.account_provider_id
    assert_nil manual.external_id
    assert_equal 1, @account.holdings.where(security: @xno, date: today).count
  end

  test "today's import leaves another Kraken coin remapped to XNO alone" do
    today = Date.current
    remapped = remapped_dot_row(today)
    xno_payload(10)

    KrakenAccount::HoldingsProcessor.new(@kraken_account.reload).process

    remapped.reload
    assert_equal 4, remapped.qty.to_i
    assert_equal "kraken_DOT_spot_#{today}", remapped.external_id
  end

  test "a failed move is rolled back and recorded for support" do
    trade = trade_entry(@account, @nano, "kraken_trade_old", source: "kraken")
    KrakenAccount::LegacySecurityReconciler.any_instance.stubs(:snapshot_holdings).raises(StandardError, "boom")

    assert_difference -> { DebugLogEntry.where(source: "KrakenAccount::LegacySecurityReconciler").count }, 1 do
      assert_equal [], reconcile
    end
    assert_equal @nano.id, trade.entryable.reload.security_id
  end

  # Two legacy records (the old XKRA one and one at the crypto venue) and no
  # XNO: the sync renames one, and the other's trades must follow in the same
  # sync rather than wait for the next.
  test "a sync that renames one legacy record moves the other's records too" do
    @xno.destroy!
    xkra = Security.create!(ticker: "CRYPTO:NANO", name: "NANO", exchange_operating_mic: "XKRA")
    trade = trade_entry(@account, xkra, "kraken_trade_xkra", source: "kraken")
    xno_payload(10)

    KrakenAccount::Processor.new(@kraken_account.reload).process

    assert_equal "CRYPTO:XNO", @nano.reload.ticker
    assert_equal @nano.id, trade.entryable.reload.security_id
  end

  test "does nothing when only the legacy security exists" do
    @xno.destroy!
    entry = trade_entry(@account, @nano, "kraken_trade_old", source: "kraken")

    reconcile

    assert_equal @nano.id, entry.entryable.reload.security_id
  end

  private

    def reconcile
      KrakenAccount::LegacySecurityReconciler.new(@kraken_account.reload).reconcile
    end

    def trade_entry(account, security, external_id, source:)
      account.entries.create!(
        date: Date.current - 5, name: "Buy NANO", amount: 8, currency: "USD",
        external_id: external_id, source: source,
        entryable: Trade.new(security: security, qty: 10, price: 0.8, currency: "USD")
      )
    end

    def xno_payload(balance)
      @kraken_account.update!(raw_payload: { "assets" => [
        { "symbol" => "XNO", "price_symbol" => "XNO", "balance" => balance.to_s, "price_usd" => "0.8", "source" => "spot" }
      ] })
    end

    # Kraken's DOT row for the day, which the user moved to CRYPTO:XNO.
    def remapped_dot_row(date)
      dot = Security.find_or_create_by!(ticker: "CRYPTO:DOT", exchange_operating_mic: KrakenAccount::SecurityResolver::EXCHANGE_MIC) { |s| s.name = "DOT" }
      row = @account.holdings.create!(
        security: @xno, qty: 4, amount: 3.2, currency: "USD", date: date, price: 0.8,
        external_id: "kraken_DOT_spot_#{date}", account_provider_id: @provider.id
      )
      row.update_columns(provider_security_id: dot.id, security_locked: true)
      row
    end

    def snapshot(security, date, external_id)
      @account.holdings.create!(
        security: security, qty: 10, amount: 8, currency: "USD", date: date, price: 0.8,
        external_id: external_id, account_provider_id: @provider.id
      )
    end
end
