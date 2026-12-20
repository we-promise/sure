# frozen_string_literal: true

require "test_helper"

class SettingsHelperTest < ActionView::TestCase
  # Views get every helper; the Trade Republic summary uses its expiry helper.
  include TradeRepublicHelper

  test "provider_summary for snaptrade is off when family has no snaptrade items" do
    @snaptrade_items = []

    assert_equal({ status: :off }, provider_summary("snaptrade"))
  end

  test "provider_summary for snaptrade is off when no item is authorized" do
    item = OpenStruct.new(credentials_configured?: false)
    @snaptrade_items = [ item ]

    assert_equal({ status: :off }, provider_summary("snaptrade"))
  end

  test "provider_summary for snaptrade reports sync-based status once an item is authorized" do
    item = OpenStruct.new(credentials_configured?: true)
    @snaptrade_items = [ item ]
    @provider_sync_health = {}

    assert_equal({ status: :ok, last_synced_at: nil }, provider_summary("snaptrade"))
  end

  test "provider_summary for trading212 reports sync-based status when connected" do
    @trading212_items = [ OpenStruct.new ]
    @provider_sync_health = {}

    assert_equal({ status: :ok, last_synced_at: nil }, provider_summary("trading212"))
  end

  test "provider_summary for trading212 is off without connections" do
    @trading212_items = []

    assert_equal({ status: :off }, provider_summary("trading212"))
  end

  test "provider_summary for enable_banking asks for re-consent when the bank rejected an unexpired session" do
    @enable_banking_items = [ EnableBankingItem.new(session_id: "session", session_expires_at: 30.days.from_now, status: :requires_update) ]

    summary = provider_summary("enable_banking")

    assert_equal :warn, summary[:status]
    assert_equal I18n.t("settings.providers.meta.reconsent_required"), summary[:meta]
  end

  # An { status: :off } summary lists a connected provider under Available.
  # One key at a time, so a summary that reads another provider's items fails too.
  test "provider_summary is not off for any connected family panel provider" do
    item = OpenStruct.new(credentials_configured?: true)

    off = Settings::ProvidersController::FAMILY_PANEL_KEYS.select do |key|
      instance_variable_set(:"@#{key}_items", [ item ])
      status = provider_summary(key)[:status]
      instance_variable_set(:"@#{key}_items", nil)
      status == :off
    end

    assert_empty off
  end

  # The summary follows the adapter's panel declaration, so a provider the
  # generator adds needs no case of its own.
  test "provider_summary summarises a newly declared panel provider from its items" do
    @gocardless_items = [ OpenStruct.new ]

    stub_const(Settings::ProvidersController, :FAMILY_PANEL_KEYS, Settings::ProvidersController::FAMILY_PANEL_KEYS + [ "gocardless" ]) do
      assert_equal({ status: :ok, last_synced_at: nil }, provider_summary("gocardless"))
    end
    assert_equal({ status: :off }, provider_summary("gocardless"))
  end

  test "provider_summary is off for a provider whose panel is not declared" do
    @brex_items = [ OpenStruct.new ]
    @financekit_items = [ OpenStruct.new ]

    assert_equal({ status: :ok, last_synced_at: nil }, provider_summary("brex"))
    stub_const(Settings::ProvidersController, :FAMILY_PANEL_KEYS, Settings::ProvidersController::FAMILY_PANEL_KEYS - [ "brex" ]) do
      assert_equal({ status: :off }, provider_summary("brex"))
    end
    assert_equal({ status: :off }, provider_summary("financekit"))
  end

  # Plaid EU has no panel of its own; its configuration form says whether it is set up.
  test "provider_summary for plaid_eu follows its configuration, whatever the key's case" do
    @provider_configurations = [ OpenStruct.new(provider_key: "plaid_eu", configured?: true) ]
    assert_equal({ status: :ok }, provider_summary(:PLAID_EU))

    @provider_configurations = [
      OpenStruct.new(provider_key: "plaid", configured?: true),
      OpenStruct.new(provider_key: "plaid_eu", configured?: false)
    ]
    assert_equal({ status: :off }, provider_summary(:PLAID_EU))
    assert_equal({ status: :ok }, provider_summary("plaid"))
  end

  test "provider_summary for truelayer asks for re-consent when a connection needs an update" do
    @truelayer_items = [ OpenStruct.new(connected?: true, requires_update?: true) ]

    summary = provider_summary("truelayer")

    assert_equal :warn, summary[:status]
    assert_equal I18n.t("settings.providers.meta.reconsent_required"), summary[:meta]
  end

  test "provider_summary for trade_republic asks for a new login once a session has expired" do
    @trade_republic_items = [ TradeRepublicItem.new(session_blob: "session", session_expires_at: 1.minute.ago) ]
    @provider_sync_health = {}

    summary = provider_summary("trade_republic")

    assert_equal :warn, summary[:status]
    assert_equal I18n.t("settings.providers.meta.login_required"), summary[:meta]
  end

  test "provider_summary for trade_republic asks for a new login after a failed last sync" do
    @trade_republic_items = [ TradeRepublicItem.new(session_blob: "session", session_expires_at: 1.minute.ago) ]
    @provider_sync_health = { "trade_republic" => { error: true } }

    summary = provider_summary("trade_republic")

    assert_equal :warn, summary[:status]
    assert_equal I18n.t("settings.providers.meta.login_required"), summary[:meta]
  end

  test "provider_summary for trade_republic reports a failed sync while the login is valid" do
    @trade_republic_items = [ TradeRepublicItem.new(session_blob: "session", session_expires_at: 5.hours.from_now) ]
    @provider_sync_health = { "trade_republic" => { error: true } }

    summary = provider_summary("trade_republic")

    assert_equal :err, summary[:status]
    assert_equal I18n.t("settings.providers.meta.sync_error"), summary[:meta]
  end

  test "provider_summary for trade_republic warns shortly before a login expires" do
    expires_at = 90.minutes.from_now
    @trade_republic_items = [ TradeRepublicItem.new(session_blob: "session", session_expires_at: expires_at) ]
    @provider_sync_health = {}

    summary = provider_summary("trade_republic")

    assert_equal :warn, summary[:status]
    assert_equal I18n.t("settings.providers.meta.login_expires_soon", time: "about 2 hours", at: I18n.l(expires_at, format: :short)), summary[:meta]
  end

  test "provider_summary for trade_republic reports sync-based status while the login is valid" do
    @trade_republic_items = [ TradeRepublicItem.new(session_blob: "session", session_expires_at: 5.hours.from_now) ]
    @provider_sync_health = {}

    assert_equal({ status: :ok, last_synced_at: nil }, provider_summary("trade_republic"))
  end

  test "provider_summary for pluggy tells an ended consent from a failed login" do
    @provider_sync_health = {}
    @pluggy_items = [ PluggyItem.new(status: :requires_update, consent_expires_at: 1.day.ago) ]
    assert_equal I18n.t("settings.providers.meta.reconsent_required"), provider_summary("pluggy")[:meta]

    @pluggy_items = [ PluggyItem.new(status: :requires_update) ]
    summary = provider_summary("pluggy")
    assert_equal :warn, summary[:status]
    assert_equal I18n.t("settings.providers.meta.login_required"), summary[:meta]
  end

  test "provider_summary for pluggy warns of a consent about to end before a bank not updated" do
    @provider_sync_health = {}
    @pluggy_items = [ PluggyItem.new(upstream_updated_at: 4.days.ago), PluggyItem.new(consent_expires_at: 3.days.from_now) ]

    summary = provider_summary("pluggy")
    assert_equal :warn, summary[:status]
    assert_equal I18n.t("settings.providers.meta.reconsent_needed", count: 3), summary[:meta]

    @pluggy_items = [ PluggyItem.new(consent_expires_at: 10.days.from_now), PluggyItem.new(consent_expires_at: 2.days.from_now) ]
    assert_equal I18n.t("settings.providers.meta.reconsent_needed", count: 2), provider_summary("pluggy")[:meta]

    @pluggy_items = [ PluggyItem.new(upstream_updated_at: 4.days.ago) ]
    assert_equal I18n.t("settings.providers.meta.no_recent_bank_update", count: 4), provider_summary("pluggy")[:meta]

    @pluggy_items = [ PluggyItem.new(upstream_updated_at: 1.day.ago) ]
    assert_equal :ok, provider_summary("pluggy")[:status]
  end
end
