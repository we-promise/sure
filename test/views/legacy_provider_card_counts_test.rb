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
  # no_accounts_key: the empty connection's prompt text, when not no_accounts_title.
  # setup_counts: the setup prompt's description counts the connection's accounts.
  # setup_key: the setup prompt's title, when not setup_needed.
  # header_summary: false for a card with no summary in its header.
  # status: the header's plain status key and its time argument, when not
  #   status with timestamp:.
  # institution_text: what marks the connection-wide line, when not INSTITUTION.
  # no_accounts_for_all: the empty connection's prompt is shown to any viewer.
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
    },
    enable_banking: {
      setup_with_linked: true,
      institution: false,
      status: [ "last_synced", :time ],
      no_accounts_key: "no_accounts_found",
      item: -> { EnableBankingItem.create!(family: families(:dylan_family), name: "Enable Banking Counts", country_code: "FI", application_id: "app", client_certificate: "cert") },
      provider_account: ->(item, index) { item.enable_banking_accounts.create!(name: "Enable Banking #{index}", uid: "eb_counts_#{index}", currency: "EUR") }
    },
    indexa_capital: {
      setup_with_linked: true,
      institution: false,
      status: [ "status_without_summary", :timestamp ],
      item: -> { IndexaCapitalItem.create!(family: families(:dylan_family), name: "Indexa Capital Counts", api_token: "token") },
      provider_account: ->(item, index) { item.indexa_capital_accounts.create!(name: "Indexa #{index}", indexa_capital_account_id: "indexa_counts_#{index}", currency: "EUR") }
    },
    snaptrade: {
      institution: true,
      status: [ "status_without_summary", :timestamp ],
      item: -> {
        SnaptradeItem.any_instance.stubs(:brokerage_summary).returns(INSTITUTION)
        SnaptradeItem.create!(family: families(:dylan_family), name: "SnapTrade Counts")
      },
      provider_account: ->(item, index) { item.snaptrade_accounts.create!(name: "SnapTrade #{index}", snaptrade_account_id: "snaptrade_counts_#{index}", currency: "USD") }
    },
    plaid: {
      institution: false,
      header_summary: false,
      setup_prompt: false,
      no_accounts_for_all: true,
      item: -> { PlaidItem.create!(family: families(:dylan_family), name: "Plaid Counts", plaid_id: "plaid_counts", access_token: "token") },
      provider_account: ->(item, index) { item.plaid_accounts.create!(name: "Plaid #{index}", plaid_id: "plaid_counts_#{index}", plaid_type: "depository", currency: "USD", current_balance: 10) }
    },
    trade_republic: {
      institution: true,
      institution_text: I18n.t("trade_republic_items.trade_republic_item.data_quality.title"),
      status: [ "synced_without_summary", :time ],
      setup_key: "accounts_need_setup",
      no_accounts_key: "no_accounts_discovered_description",
      item: -> { TradeRepublicItem.create!(family: families(:dylan_family), name: "Trade Republic Counts", currency: "EUR", phone_number: "+491700000941") },
      provider_account: ->(item, index) { item.trade_republic_accounts.create!(name: "Trade Republic #{index}", trade_republic_account_id: "tr_counts_#{index}", currency: "EUR", kind: %w[portfolio cash crypto][index]) }
    },
    ibkr: {
      institution: false,
      status: [ "synced_without_summary", :time ],
      setup_key: "accounts_need_setup",
      no_accounts_key: "no_accounts_discovered_description",
      item: -> { IbkrItem.create!(family: families(:dylan_family), name: "IBKR Counts", query_id: "query_counts", token: "token") },
      provider_account: ->(item, index) { item.ibkr_accounts.create!(name: "IBKR #{index}", ibkr_account_id: "ibkr_counts_#{index}", currency: "USD") }
    },
    sharesight: {
      institution: false,
      status: [ "synced_without_summary", :time ],
      setup_key: "accounts_need_setup",
      no_accounts_key: "no_accounts_discovered_description",
      item: -> { SharesightItem.create!(family: families(:dylan_family), name: "Sharesight Counts", client_id: "client", client_secret: "secret") },
      provider_account: ->(item, index) { item.sharesight_accounts.create!(name: "Sharesight #{index}", sharesight_account_id: "sharesight_counts_#{index}", currency: "AUD") }
    },
    trading212: {
      institution: false,
      status: [ "synced_without_summary", :time ],
      setup_key: "accounts_need_setup",
      no_accounts_key: "no_accounts_discovered_description",
      item: -> { Trading212Item.create!(family: families(:dylan_family), name: "Trading 212 Counts", api_key: "key", api_secret: "secret", environment: "live", currency: "USD") },
      provider_account: ->(item, index) { item.trading212_accounts.create!(name: "Trading 212 #{index}", trading212_account_id: "t212_counts_#{index}", currency: "USD") }
    },
    moomoo: {
      institution: false,
      status: [ "synced_without_summary", :time ],
      setup_key: "accounts_need_setup",
      no_accounts_key: "no_accounts_discovered_description",
      item: -> { MoomooItem.create!(family: families(:dylan_family), name: "moomoo Counts", oauth_client_id: "client", refresh_token: "token") },
      provider_account: ->(item, index) {
        item.moomoo_accounts.create!(name: "moomoo #{index}", moomoo_account_id: "moomoo_counts_#{index}", account_kind: "securities", currency: "SGD", enable_markets: [ 6 ])
      }
    }
  }.freeze

  # The last sync's stats, with an account count no fixture produces and a
  # skipped transaction that names an account.
  STATS = {
    "total_accounts" => 7, "linked_accounts" => 2, "unlinked_accounts" => 5,
    "tx_seen" => 3, "tx_skipped" => 1, "skip_details" => [ { "name" => "Payroll run 941", "reason" => "excluded" } ]
  }.freeze

  ACCOUNT_SYNC_ERROR = "Account sync 941 failed".freeze
  ITEM_SYNC_ERROR = "Connection sync 941 failed".freeze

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
          header_summary: provider.fetch(:header_summary, true), institution: provider[:institution], counts: true, names: true,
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
        { header_summary: provider.fetch(:header_summary, true), institution: provider[:institution], counts: true, names: true, setup: false },
        details.slice(:header_summary, :institution, :counts, :names, :setup)
      )
    end

    # Before any account is linked there is none to compare, so only an admin
    # gets the counts, as on the kit card.
    test "#{key}: only an admin gets the counts and setup prompt for a connection with nothing linked" do
      item, = build_connection(provider, linked: 0, unlinked: 1)

      assert_equal(
        { header_summary: provider.fetch(:header_summary, true), counts: true, setup: provider.fetch(:setup_prompt, true) },
        render_card(key, item, user: :family_admin, visible: []).slice(:header_summary, :counts, :setup)
      )
      assert_equal(
        { header_summary: false, institution: false, counts: false, setup: false },
        render_card(key, item, user: :family_member, visible: []).slice(:header_summary, :institution, :counts, :setup)
      )
    end

    test "#{key}: only an admin gets the no-accounts prompt for a connection with no accounts" do
      item, = build_connection(provider, linked: 0, unlinked: 0)

      assert render_card(key, item, user: :family_admin, visible: [])[:no_accounts]
      assert_equal provider.fetch(:no_accounts_for_all, false), render_card(key, item, user: :family_member, visible: [])[:no_accounts]
    end
  end

  # The cards whose header shows the latest sync's error. Plaid shows only its
  # error label, without the message.
  SYNC_ERROR_CARDS = %i[
    akahu up wise fio monobank questrade truelayer sophtron simplefin
    indexa_capital snaptrade plaid trade_republic ibkr sharesight trading212 moomoo
  ].freeze

  # An item's sync schedules one sync per account, and a failed account sync's
  # error is that account's. A viewer gets it only for an account they see. The
  # item sync's own error can name accounts too, so a viewer of only some
  # accounts gets a generic label in its place.
  SYNC_ERROR_CARDS.each do |key|
    test "#{key}: a member shown one of two accounts gets no error from the other account's sync" do
      item, shared, hidden = build_connection(PROVIDERS[key], linked: 2, unlinked: 0)
      fail_account_sync(item, hidden)

      html = render_html(key, item, user: :family_member, visible: [ shared ])

      assert_equal({ message: false, label: false, generic: false }, sync_error_details(key, html, ACCOUNT_SYNC_ERROR))
    end

    test "#{key}: a member shown one of two accounts gets the error from that account's sync" do
      item, shared, = build_connection(PROVIDERS[key], linked: 2, unlinked: 0)
      fail_account_sync(item, shared)

      html = render_html(key, item, user: :family_member, visible: [ shared ])

      assert sync_error_details(key, html, ACCOUNT_SYNC_ERROR)[key == :plaid ? :label : :message]
    end

    test "#{key}: an admin gets the error from an account's sync" do
      item, _shared, hidden = build_connection(PROVIDERS[key], linked: 2, unlinked: 0)
      fail_account_sync(item, hidden)

      html = render_html(key, item, user: :family_admin, visible: item.accounts.to_a)

      assert sync_error_details(key, html, ACCOUNT_SYNC_ERROR)[key == :plaid ? :label : :message]
    end

    test "#{key}: only a viewer of every account gets the connection's own sync error" do
      item, shared, = build_connection(PROVIDERS[key], linked: 2, unlinked: 0)
      item.syncs.ordered.first.update!(status: "failed", error: ITEM_SYNC_ERROR)

      partial = render_html(key, item, user: :family_member, visible: [ shared ])
      admin = render_html(key, item, user: :family_admin, visible: item.accounts.to_a)

      assert_equal({ message: false, label: true, generic: key != :plaid }, sync_error_details(key, partial, ITEM_SYNC_ERROR))
      assert_equal({ message: key != :plaid, label: true, generic: false }, sync_error_details(key, admin, ITEM_SYNC_ERROR))
    end
  end

  # The cards whose sync summary shows activities still being fetched. A viewer
  # of only some accounts is told only about the fetches of accounts they see.
  ACTIVITIES_PENDING_CARDS = %i[snaptrade indexa_capital].freeze

  ACTIVITIES_PENDING_CARDS.each do |key|
    test "#{key}: a member shown one of two accounts gets no fetching indicator from the other account" do
      item, shared, hidden = build_connection(PROVIDERS[key], linked: 2, unlinked: 0)
      before = activities_pending_details(key, item, user: :family_member, visible: [ shared ])
      mark_activities_pending(item, hidden)

      assert_equal({ panel: false, fetching: false }, before)
      assert_equal before, activities_pending_details(key, item, user: :family_member, visible: [ shared ])
    end

    test "#{key}: a member shown one of two accounts gets the fetching indicator from that account" do
      item, shared, = build_connection(PROVIDERS[key], linked: 2, unlinked: 0)
      mark_activities_pending(item, shared)

      assert_equal({ panel: true, fetching: true }, activities_pending_details(key, item, user: :family_member, visible: [ shared ]))
    end

    test "#{key}: an admin who sees every account gets the fetching indicator from any account" do
      item, _shared, hidden = build_connection(PROVIDERS[key], linked: 2, unlinked: 0)
      assert_not activities_pending_details(key, item, user: :family_admin, visible: item.accounts.to_a)[:fetching]
      mark_activities_pending(item, hidden)

      assert_equal({ panel: true, fetching: true }, activities_pending_details(key, item, user: :family_admin, visible: item.accounts.to_a))
    end
  end

  # Enable Banking shows its connection's own sync error in the sync summary.
  test "enable_banking: only a viewer of every account gets the connection's own sync error" do
    item, shared, = build_connection(PROVIDERS[:enable_banking], linked: 2, unlinked: 0)
    item.syncs.ordered.first.update!(status: "failed", error: ITEM_SYNC_ERROR)
    generic = I18n.t("provider_sync_summary.health.sync_failed")

    partial = render_html(:enable_banking, item, user: :family_member, visible: [ shared ])
    admin = render_html(:enable_banking, item, user: :family_admin, visible: item.accounts.to_a)

    assert_equal [ false, true ], [ partial.include?(ITEM_SYNC_ERROR), partial.include?(generic) ]
    assert_equal [ true, false ], [ admin.include?(ITEM_SYNC_ERROR), admin.include?(generic) ]
  end

  # SimpleFIN's status line counts transactions across every linked account.
  test "simplefin: only a viewer of the whole connection gets the stale pending count" do
    item, _shared, hidden = build_connection(PROVIDERS[:simplefin], linked: 2, unlinked: 0)
    hidden.entries.create!(
      date: 10.days.ago.to_date, name: "Pending 941", amount: 5, currency: "USD",
      entryable: Transaction.new(extra: { "simplefin" => { "pending" => true } })
    )
    pending = I18n.t("simplefin_items.stale_pending_status.message", count: 1, days: 8)

    assert_not simplefin_html(item, user: :family_member, visible: item.accounts.to_a.excluding(hidden)).include?(pending)
    assert simplefin_html(item, user: :family_admin, visible: item.accounts.to_a).include?(pending)
  end

  # The sync summary's health section repeats the count; the status line is the
  # one marked with its note.
  test "simplefin: only a viewer of the whole connection gets the reconciled pending status line" do
    item, shared, = build_connection(PROVIDERS[:simplefin], linked: 2, unlinked: 0)
    item.syncs.create!(status: "completed", completed_at: 1.minute.ago, sync_stats: STATS.merge("pending_reconciled" => 3))
    reconciled = ERB::Util.html_escape(I18n.t("simplefin_items.simplefin_item.reconciled_details_note"))

    assert_not simplefin_html(item, user: :family_member, visible: [ shared ]).include?(reconciled)
    assert simplefin_html(item, user: :family_admin, visible: item.accounts.to_a).include?(reconciled)
  end

  private
    def simplefin_html(item, user:, visible:)
      render_html(:simplefin, item, user: user, visible: visible)
    end

    def render_html(key, item, user:, visible:)
      Current.stubs(:user).returns(users(user))
      ApplicationController.render(partial: "#{key}_items/#{key}_item", locals: { "#{key}_item": item, visible_accounts: visible })
    end

    def fail_account_sync(item, account)
      account.syncs.create!(parent: item.syncs.ordered.first, status: "failed", error: ACCOUNT_SYNC_ERROR)
    end

    def mark_activities_pending(item, account)
      item.public_send(:"#{item.class.name.delete_suffix("Item").underscore}_accounts")
        .find { |provider_account| provider_account.linked_account == account }
        .update!(activities_fetch_pending: true)
    end

    def activities_pending_details(key, item, user:, visible:)
      html = render_html(key, item, user: user, visible: visible)
      { panel: html.include?(I18n.t("provider_sync_summary.title")), fetching: html.include?(I18n.t("provider_sync_summary.trades.fetching")) }
    end

    def sync_error_details(key, html, message)
      label = ERB::Util.html_escape(I18n.t("#{key}_items.#{key}_item.error"))
      generic = html.include?(I18n.t("provider_sync_summary.health.sync_failed"))
      { message: html.include?(message), label: html.include?(%(<span class="text-destructive">#{label}</span>)), generic: generic }
    end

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
      provider = PROVIDERS[key]
      card_t = ->(name, **options) { I18n.t("#{key}_items.#{key}_item.#{name}", **options) }
      synced_ago = ApplicationController.helpers.time_ago_in_words(item.last_synced_at)
      status_key, status_arg = provider.fetch(:status, [ "status", :timestamp ])

      {
        header_summary: provider.fetch(:header_summary, true) && html.include?(ERB::Util.html_escape(item.sync_status_summary)),
        status: html.include?(ERB::Util.html_escape(card_t.call(status_key, status_arg => synced_ago))),
        institution: html.include?(ERB::Util.html_escape(provider.fetch(:institution_text, INSTITUTION))),
        counts: html.include?(I18n.t("provider_sync_summary.accounts.total", count: STATS["total_accounts"])),
        names: html.include?("Payroll run 941"),
        setup: html.include?(card_t.call(provider.fetch(:setup_key, "setup_needed"))) || html.include?(card_t.call("more_accounts_available", count: 1)),
        setup_counts: provider.fetch(:setup_counts, false) &&
          html.include?(ERB::Util.html_escape(card_t.call("setup_description", linked: item.linked_accounts_count, total: item.total_accounts_count))),
        no_accounts: html.include?(card_t.call(provider.fetch(:no_accounts_key, "no_accounts_title")))
      }
    end
end
