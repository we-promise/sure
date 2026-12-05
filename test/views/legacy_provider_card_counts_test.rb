require "test_helper"

# The legacy provider cards follow the kit card's rule
# (ProviderItem::CardComponent.whole_connection_visible?): a viewer who cannot
# see every linked account gets no connection-wide counts, in the header or in
# the sync summary, and only an admin gets the setup prompt.
class LegacyProviderCardCountsTest < ActiveSupport::TestCase
  INSTITUTION = "Hidden Bank 941".freeze

  # institution: the card names the connection's institution in its header.
  # setup_with_linked: the card prompts an admin to set up unlinked accounts
  #   even once some are linked; the others prompt only before any is.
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

    test "#{key}: an admin keeps the header summary, the counts and the names" do
      item, = build_connection(provider, linked: 2, unlinked: 1)

      details = render_card(key, item, user: :family_admin, visible: item.accounts.to_a)

      assert_equal(
        { header_summary: true, institution: provider[:institution], counts: true, names: true, setup_counts: provider[:setup_counts] },
        details.slice(:header_summary, :institution, :counts, :names, :setup_counts)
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
        { header_summary: true, counts: true, setup: true },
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
        setup: html.include?(card_t.call("setup_needed")),
        setup_counts: PROVIDERS[key][:setup_counts] &&
          html.include?(ERB::Util.html_escape(card_t.call("setup_description", linked: item.linked_accounts_count, total: item.total_accounts_count))),
        no_accounts: html.include?(card_t.call("no_accounts_title"))
      }
    end
end
