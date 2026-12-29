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

  test "leaves a locked snapshot alone" do
    day = Date.current - 3
    locked = snapshot(@nano, day, "kraken_NANO_spot_#{day}")
    locked.update_columns(security_locked: true)

    reconcile

    assert_equal @nano.id, locked.reload.security_id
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

    def snapshot(security, date, external_id)
      @account.holdings.create!(
        security: security, qty: 10, amount: 8, currency: "USD", date: date, price: 0.8,
        external_id: external_id, account_provider_id: @provider.id
      )
    end
end
