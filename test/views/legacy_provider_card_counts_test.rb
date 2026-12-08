require "test_helper"

# The legacy provider cards follow the kit card's rule
# (ProviderItem::CardComponent.whole_connection_visible?): a viewer who cannot
# see every linked account gets no connection-wide counts, in the header or in
# the sync summary, and only an admin gets the setup prompt.
class LegacyProviderCardCountsTest < ActiveSupport::TestCase
  INSTITUTION = "Hidden Bank 941".freeze

  # institution: the card names the connection's institution in its header.
  # setup_prompt: false for a card with no setup prompt.
  # setup_with_linked: the card prompts an admin to set up unlinked accounts
  #   even once some are linked; the others prompt only before any is.
  # no_accounts_key: the empty connection's prompt title, when not no_accounts_title.
  # setup_counts: the setup prompt's description counts the connection's accounts.
  PROVIDERS = {
    akahu: {
      setup_with_linked: true,
      institution: true,
      setup_counts: true,
      item: -> {
        AkahuItem.any_instance.stubs(:institution_summary).returns(INSTITUTION)
        AkahuItem.create!(family: families(:dylan_family), name: "Akahu Counts", app_token: "app", user_token: "user")
      },
      provider_account: ->(item, index) { item.akahu_accounts.create!(name: "Akahu #{index}", account_id: "acc_counts_#{index}", currency: "NZD") }
    },
    binance: {
      setup_with_linked: true,
      institution: false,
      setup_counts: false,
      item: -> { binance_items(:one).tap { |item| item.binance_accounts.destroy_all } },
      provider_account: ->(item, index) { item.binance_accounts.create!(name: "Binance #{index}", account_type: "spot_#{index}", currency: "USD") }
    },
    coinspot: {
      institution: false,
      setup_counts: false,
      item: -> { coinspot_items(:one).tap { |item| item.coinspot_accounts.destroy_all } },
      provider_account: ->(item, index) { item.coinspot_accounts.create!(name: "CoinSpot #{index}", account_id: "cs_counts_#{index}", account_type: "combined", currency: "AUD") }
    },
    up: {
      setup_with_linked: true,
      setup_counts: true,
      institution: true,
      item: -> {
        UpItem.any_instance.stubs(:institution_summary).returns(INSTITUTION)
        UpItem.create!(family: families(:dylan_family), name: "Up Counts", access_token: "token")
      },
      provider_account: ->(item, index) { item.up_accounts.create!(name: "Up #{index}", account_id: "up_counts_#{index}", currency: "AUD") }
    },
    wise: {
      setup_with_linked: true,
      setup_counts: true,
      institution: false,
      item: -> { WiseItem.create!(family: families(:dylan_family), name: "Wise Counts", token: "token", profile_id: "profile_counts", profile_type: "personal") },
      provider_account: ->(item, index) { item.wise_accounts.create!(name: "Wise #{index}", balance_id: "wise_counts_#{index}", currency: "EUR") }
    },
    fio: {
      setup_with_linked: true,
      institution: false,
      item: -> { FioItem.create!(family: families(:dylan_family), name: "Fio Counts", token: "token") },
      provider_account: ->(item, index) { item.fio_accounts.create!(name: "Fio #{index}", fio_account_id: "fio_counts_#{index}", currency: "CZK") }
    },
    kraken: {
      institution: false,
      item: -> { KrakenItem.create!(family: families(:dylan_family), name: "Kraken Counts", api_key: "key", api_secret: "secret") },
      provider_account: ->(item, index) { item.kraken_accounts.create!(name: "Kraken #{index}", account_id: "kraken_counts_#{index}", account_type: "combined", currency: "USD") }
    },
    coinstats: {
      institution: false,
      setup_prompt: false,
      no_accounts_key: "no_wallets_title",
      item: -> { CoinstatsItem.create!(family: families(:dylan_family), name: "CoinStats Counts", api_key: "key") },
      provider_account: ->(item, index) { item.coinstats_accounts.create!(name: "CoinStats #{index}", account_id: "coinstats_counts_#{index}", currency: "USD") }
    },
    monobank: {
      setup_with_linked: true,
      setup_counts: true,
      institution: true,
      item: -> {
        MonobankItem.any_instance.stubs(:institution_summary).returns(INSTITUTION)
        MonobankItem.create!(family: families(:dylan_family), name: "Monobank Counts", access_token: "token")
      },
      provider_account: ->(item, index) { item.monobank_accounts.create!(name: "Monobank #{index}", account_id: "mono_counts_#{index}", currency: "UAH") }
    },
    redbark: {
      setup_with_linked: true,
      institution: false,
      item: -> { RedbarkItem.create!(family: families(:dylan_family), name: "Redbark Counts", api_key: "key") },
      provider_account: ->(item, index) { item.redbark_accounts.create!(name: "Redbark #{index}", redbark_account_id: "redbark_counts_#{index}", currency: "AUD") }
    },
    coinbase: {
      institution: false,
      item: -> { CoinbaseItem.create!(family: families(:dylan_family), name: "Coinbase Counts", api_key: "key", api_secret: "secret") },
      provider_account: ->(item, index) { item.coinbase_accounts.create!(name: "Coinbase #{index}", account_id: "coinbase_counts_#{index}", currency: "USD") }
    },
    questrade: {
      setup_with_linked: true,
      setup_counts: true,
      institution: false,
      item: -> { QuestradeItem.create!(family: families(:dylan_family), name: "Questrade Counts", refresh_token: "token") },
      provider_account: ->(item, index) { item.questrade_accounts.create!(name: "Questrade #{index}", questrade_account_id: "questrade_counts_#{index}", currency: "CAD") }
    },
    truelayer: {
      setup_with_linked: true,
      setup_counts: true,
      institution: false,
      item: -> { TruelayerItem.create!(family: families(:dylan_family), name: "TrueLayer Counts", client_id: "client", client_secret: "secret") },
      provider_account: ->(item, index) { item.truelayer_accounts.create!(name: "TrueLayer #{index}", account_id: "truelayer_counts_#{index}", currency: "GBP") }
    },
    sophtron: {
      setup_with_linked: true,
      setup_counts: true,
      institution: true,
      item: -> {
        SophtronItem.any_instance.stubs(:institution_summary).returns(INSTITUTION)
        SophtronItem.create!(family: families(:dylan_family), name: "Sophtron Counts", user_id: "user", access_key: "key")
      },
      provider_account: ->(item, index) { item.sophtron_accounts.create!(name: "Sophtron #{index}", account_id: "sophtron_counts_#{index}", currency: "USD", balance: 10) }
    },
    simplefin: {
      institution: true,
      item: -> {
        SimplefinItem.any_instance.stubs(:institution_summary).returns(INSTITUTION)
        SimplefinItem.create!(family: families(:dylan_family), name: "SimpleFIN Counts", access_url: "https://example.com/access")
      },
      provider_account: ->(item, index) { item.simplefin_accounts.create!(name: "SimpleFIN #{index}", account_id: "simplefin_counts_#{index}", account_type: "depository", currency: "USD", current_balance: 10) }
    }
  }.freeze

  # The last sync's stats, with an account count no fixture produces and a
  # skipped transaction that names an account.
  STATS = {
    "total_accounts" => 7, "linked_accounts" => 2, "unlinked_accounts" => 5,
    "tx_seen" => 3, "tx_skipped" => 1, "skip_details" => [ { "name" => "Payroll run 941", "reason" => "excluded" } ]
  }.freeze

  PROVIDERS.each do |key, provider|
    test "#{key}: a member shown one of two linked accounts gets no connection counts or setup prompt" do
      item, shared, _hidden = build_connection(provider, linked: 2, unlinked: 1)

      details = render_card(key, item, user: :family_member, visible: [ shared ])

      assert_equal(
        { header_summary: false, status: true, institution: false, counts: false, names: false, setup: false },
        details.except(:no_accounts, :setup_counts)
      )
    end

    test "#{key}: an admin keeps the header summary, the counts, the names and the setup prompt" do
      item, = build_connection(provider, linked: 2, unlinked: 1)

      details = render_card(key, item, user: :family_admin, visible: item.accounts.to_a)

      assert_equal(
        {
          header_summary: true, institution: provider[:institution], counts: true, names: true,
          setup: provider.fetch(:setup_with_linked, false), setup_counts: provider.fetch(:setup_counts, false)
        },
        details.slice(:header_summary, :institution, :counts, :names, :setup, :setup_counts)
      )
    end

    # An admin is not shared every account either, so an admin shown part of
    # the connection gets no connection-wide counts, the setup prompt's included,
    # but keeps the prompt itself.
    test "#{key}: an admin shown one of two linked accounts gets no connection counts" do
      item, shared, _hidden = build_connection(provider, linked: 2, unlinked: 1)

      details = render_card(key, item, user: :family_admin, visible: [ shared ])

      assert_equal(
        {
          header_summary: false, status: true, institution: false, counts: false, names: false,
          setup: provider.fetch(:setup_with_linked, false), setup_counts: false
        },
        details.slice(:header_summary, :status, :institution, :counts, :names, :setup, :setup_counts)
      )
    end

    # Unlinked provider accounts are outside the rule, as on the kit card: a
    # member who sees every linked account gets the counts, "1 need setup"
    # included, but never the setup prompt.
    test "#{key}: a member who sees every linked account keeps the counts but gets no setup prompt" do
      item, = build_connection(provider, linked: 2, unlinked: 1)

      details = render_card(key, item, user: :family_member, visible: item.accounts.to_a)

      assert_equal(
        { header_summary: true, institution: provider[:institution], counts: true, names: true, setup: false },
        details.slice(:header_summary, :institution, :counts, :names, :setup)
      )
    end

    # Before any account is linked there is none to compare, so only an admin
    # gets the counts, as on the kit card.
    test "#{key}: only an admin gets the counts and setup prompt for a connection with nothing linked" do
      item, = build_connection(provider, linked: 0, unlinked: 1)

      assert_equal(
        { header_summary: true, counts: true, setup: provider.fetch(:setup_prompt, true) },
        render_card(key, item, user: :family_admin, visible: []).slice(:header_summary, :counts, :setup)
      )
      assert_equal(
        { header_summary: false, counts: false, setup: false },
        render_card(key, item, user: :family_member, visible: []).slice(:header_summary, :counts, :setup)
      )
    end

    test "#{key}: only an admin gets the no-accounts prompt for a connection with no accounts" do
      item, = build_connection(provider, linked: 0, unlinked: 0)

      assert render_card(key, item, user: :family_admin, visible: [])[:no_accounts]
      assert_not render_card(key, item, user: :family_member, visible: [])[:no_accounts]
    end
  end

  private
    def build_connection(provider, linked:, unlinked:)
      item = instance_exec(&provider[:item])
      accounts = Array.new(linked) do |index|
        account = item.family.accounts.create!(name: "Counts Linked #{index}", balance: 10, currency: "USD", accountable: Depository.new)
        AccountProvider.create!(account: account, provider: instance_exec(item, index, &provider[:provider_account]))
        account
      end
      unlinked.times { |index| instance_exec(item, linked + index, &provider[:provider_account]) }
      item.syncs.create!(status: "completed", completed_at: 1.hour.ago, sync_stats: STATS)

      [ item.reload, *accounts ]
    end

    def render_card(key, item, user:, visible:)
      Current.stubs(:user).returns(users(user))
      html = ApplicationController.render(
        partial: "#{key}_items/#{key}_item",
        locals: { "#{key}_item": item, visible_accounts: visible }
      )
      card_t = ->(name, **options) { I18n.t("#{key}_items.#{key}_item.#{name}", **options) }
      synced_ago = ApplicationController.helpers.time_ago_in_words(item.last_synced_at)

      {
        header_summary: html.include?(ERB::Util.html_escape(item.sync_status_summary)),
        status: html.include?(ERB::Util.html_escape(card_t.call("status", timestamp: synced_ago))),
        institution: html.include?(INSTITUTION),
        counts: html.include?(I18n.t("provider_sync_summary.accounts.total", count: STATS["total_accounts"])),
        names: html.include?("Payroll run 941"),
        setup: html.include?(card_t.call("setup_needed")) || html.include?(card_t.call("more_accounts_available", count: 1)),
        setup_counts: PROVIDERS[key].fetch(:setup_counts, false) &&
          html.include?(ERB::Util.html_escape(card_t.call("setup_description", linked: item.linked_accounts_count, total: item.total_accounts_count))),
        no_accounts: html.include?(card_t.call(PROVIDERS[key].fetch(:no_accounts_key, "no_accounts_title")))
      }
    end
end
