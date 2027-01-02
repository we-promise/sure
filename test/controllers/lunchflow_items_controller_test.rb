require "test_helper"

class LunchflowItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "update from the page re-renders the panel in place instead of leaving for accounts" do
    patch lunchflow_item_url(lunchflow_items(:one)),
          params: { lunchflow_item: { name: "Renamed Lunch Flow" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "lunchflow-providers-panel"
    assert_includes response.body, %(id="lunchflow-providers-panel")
    assert_equal "Renamed Lunch Flow", lunchflow_items(:one).reload.name
  end

  test "update from the page saves the import start date" do
    patch lunchflow_item_url(lunchflow_items(:one)),
          params: { lunchflow_item: { sync_start_date: "2026-01-15" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "lunchflow-providers-panel"
    assert_includes response.body, %(value="2026-01-15")
    assert_equal Date.new(2026, 1, 15), lunchflow_items(:one).reload.sync_start_date.to_date
  end

  test "update from the page clears the import start date" do
    lunchflow_items(:one).update!(sync_start_date: Date.new(2026, 1, 15))

    patch lunchflow_item_url(lunchflow_items(:one)),
          params: { lunchflow_item: { sync_start_date: "" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "lunchflow-providers-panel"
    assert_nil lunchflow_items(:one).reload.sync_start_date
  end

  test "the re-rendered panel leaves the API key field empty instead of echoing the stored key" do
    item = lunchflow_items(:one)
    item.update!(api_key: "lf-stored-key-5c1e")

    patch lunchflow_item_url(item), params: { lunchflow_item: { name: "Renamed Lunch Flow" } }, as: :turbo_stream

    assert_select "form[action=?] input[name=?]", lunchflow_item_path(item), "lunchflow_item[api_key]" do |inputs|
      assert_nil inputs.first["value"]
    end
    assert_not_includes response.body, "lf-stored-key-5c1e"
  end

  test "update with the API key left blank changes the other fields and keeps the stored key" do
    item = lunchflow_items(:one)
    item.update!(api_key: "lf-stored-key-5c1e")

    patch lunchflow_item_url(item),
          params: { lunchflow_item: { name: "Renamed Lunch Flow", api_key: "" } },
          as: :turbo_stream

    item.reload
    assert_equal "Renamed Lunch Flow", item.name
    assert_equal "lf-stored-key-5c1e", item.api_key
  end

  test "update ignores a base URL, which the client never uses" do
    item = lunchflow_items(:one)
    item.update_columns(base_url: nil)

    patch lunchflow_item_url(item),
          params: { lunchflow_item: { name: "Renamed Lunch Flow", base_url: "https://lunchflow.app/api/v2" } },
          as: :turbo_stream

    item.reload
    assert_equal "Renamed Lunch Flow", item.name
    assert_nil item.base_url
  end

  test "an edit with a whitespace-only API key keeps the stored one" do
    item = lunchflow_items(:one)
    item.update!(api_key: "lf-stored-key-5c1e")

    patch lunchflow_item_url(item), params: { lunchflow_item: { api_key: "   " } }, as: :turbo_stream

    assert_equal "lf-stored-key-5c1e", item.reload.api_key
  end

  test "update with a new API key replaces the stored key" do
    item = lunchflow_items(:one)

    patch lunchflow_item_url(item), params: { lunchflow_item: { api_key: "lf-rotated-key" } }, as: :turbo_stream

    assert_equal "lf-rotated-key", item.reload.api_key
  end

  test "invalid create from the page shows the error in the panel" do
    post lunchflow_items_url,
         params: { lunchflow_item: { name: "Second Lunch Flow", api_key: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "lunchflow-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("Api key can't be blank")
  end

  test "invalid non-Turbo update redirects back instead of rendering a missing template" do
    patch lunchflow_item_url(lunchflow_items(:one)),
          params: { lunchflow_item: { name: "" } },
          headers: { "HTTP_REFERER" => settings_providers_url }

    assert_redirected_to settings_providers_url
    assert_match "Name can't be blank", flash[:alert]
  end

  test "setup accounts renders German subtype options without English fallbacks" do
    ensure_tailwind_build
    stub_lunchflow_accounts([])
    @user.update!(locale: "de")

    get setup_accounts_lunchflow_item_url(lunchflow_items(:one))

    assert_response :success
    assert_select "title", text: "Lunch‑Flow-Konten einrichten"
    assert_select "[role=option]", text: "Untertyp auswählen"
    assert_select "[role=option]", text: "Typ auswählen"

    [
      "Nicht registriertes Anlagekonto",
      "FHSA (Sparkonto für den ersten Immobilienkauf)",
      "RDSP (registrierter Sparplan für Menschen mit Behinderung)",
      "DPSP (aufgeschobener Gewinnbeteiligungsplan)",
      "PRPP (gemeinschaftlicher registrierter Altersvorsorgeplan)",
      "LIF (lebenslanger Einkommensfonds)",
      "LRIF (gebundener Altersvorsorge-Einkommensfonds)",
      "PRIF (vorgeschriebener registrierter Altersvorsorge-Einkommensfonds)",
      "RLIF (beschränkter lebenslanger Einkommensfonds)",
      "Assurance Vie",
      "Eigenheimkredit",
      "Kreditlinie",
      "Unternehmenskredit"
    ].each do |label|
      assert_select "[role=option]", text: label
    end

    assert_select "[role=option]", text: "UGMA-Treuhandkonto"

    refute_includes response.body, "Select subtype"
    refute_includes response.body, "Select type"
    refute_includes response.body, "First Home Savings Account"
    refute_includes response.body, "UGMA Custodial Account"
  end

  test "setup accounts preserves the English title and placeholders" do
    ensure_tailwind_build
    stub_lunchflow_accounts([])
    @user.update!(locale: "en")

    get setup_accounts_lunchflow_item_url(lunchflow_items(:one))

    assert_response :success
    assert_select "title", text: "Set Up Lunch Flow Accounts"
    assert_select "[role=option]", text: "Select subtype"
    assert_select "[role=option]", text: "Select type"
  end

  test "account setup localizes an unexpected error in German" do
    @user.update!(locale: "de")
    lunchflow_account = lunchflow_accounts(:investment_account)
    LunchflowItem::AccountFlow.any_instance.stubs(:complete_setup!).raises(StandardError, "Synthetic failure")

    post complete_account_setup_lunchflow_item_url(lunchflow_items(:one)), params: {
      account_types: { lunchflow_account.id => "Investment" },
      account_subtypes: { lunchflow_account.id => "brokerage" }
    }

    assert_redirected_to accounts_path
    assert_equal "Konten konnten nicht angelegt werden: Ein unerwarteter Fehler ist aufgetreten. Versuch es noch einmal.", flash[:alert]
  end

  test "account setup preserves the unexpected error in English" do
    @user.update!(locale: "en")
    lunchflow_account = lunchflow_accounts(:investment_account)
    LunchflowItem::AccountFlow.any_instance.stubs(:complete_setup!).raises(StandardError, "Synthetic failure")

    post complete_account_setup_lunchflow_item_url(lunchflow_items(:one)), params: {
      account_types: { lunchflow_account.id => "Investment" },
      account_subtypes: { lunchflow_account.id => "brokerage" }
    }

    assert_redirected_to accounts_path
    assert_equal "Failed to create accounts: An unexpected error occurred", flash[:alert]
  end

  test "account selection localizes an unexpected error in German" do
    @user.update!(locale: "de")
    LunchflowItem.any_instance.stubs(:lunchflow_provider).raises(StandardError, "Synthetic failure")

    get select_accounts_lunchflow_items_url

    assert_response :success
    assert_includes response.body, "Ein unerwarteter Fehler ist aufgetreten. Versuch es später noch einmal."
    refute_includes response.body, "An unexpected error occurred. Please try again later."
    assert I18n.exists?("lunchflow_items.api_error.unexpected_error", :de, fallback: false)
    assert_equal "An unexpected error occurred. Please try again later.",
                 I18n.t("lunchflow_items.api_error.unexpected_error", locale: :en, fallback: false)
  end

  test "existing-account selection localizes an unexpected error in German" do
    @user.update!(locale: "de")
    LunchflowItem.any_instance.stubs(:lunchflow_provider).raises(StandardError, "Synthetic failure")

    get select_existing_account_lunchflow_items_url(account_id: accounts(:depository).id)

    assert_response :success
    assert_includes response.body, "Ein unerwarteter Fehler ist aufgetreten. Versuch es später noch einmal."
    refute_includes response.body, "An unexpected error occurred. Please try again later."
  end

  test "account selection tells a provider error from an unexpected one in German" do
    @user.update!(locale: "de")
    LunchflowItem.any_instance.stubs(:lunchflow_provider).raises(
      Provider::Lunchflow::LunchflowError,
      "Provider-specific failure"
    )

    get select_accounts_lunchflow_items_url

    assert_response :success
    assert_includes response.body, I18n.t("provider_items.provider_errors.unavailable", locale: :de)
    refute_includes response.body, "Provider-specific failure"
    refute_includes response.body, "Ein unerwarteter Fehler ist aufgetreten. Versuch es später noch einmal."
  end

  test "select accounts masks the iban to the last 4 characters" do
    provider = mock("lunchflow_provider")
    provider.stubs(:get_accounts).returns(accounts: [
      { id: "acc_1", name: "Checking", iban: "DE89370400440532013000", institution_name: "Test Bank", currency: "EUR", status: "active" } # pipelock:ignore IBAN
    ])
    LunchflowItem.any_instance.stubs(:lunchflow_provider).returns(provider)

    get select_accounts_lunchflow_items_url

    assert_response :success
    assert_includes response.body, "•3000"
    refute_includes response.body, "DE89370400440532013000" # pipelock:ignore IBAN
  end

  test "select existing account masks the iban to the last 4 characters" do
    provider = mock("lunchflow_provider")
    provider.stubs(:get_accounts).returns(accounts: [
      { id: "acc_1", name: "Checking", iban: "DE89370400440532013000", institution_name: "Test Bank", currency: "EUR", status: "active" } # pipelock:ignore IBAN
    ])
    LunchflowItem.any_instance.stubs(:lunchflow_provider).returns(provider)

    get select_existing_account_lunchflow_items_url(account_id: accounts(:depository).id)

    assert_response :success
    assert_includes response.body, "•3000"
    refute_includes response.body, "DE89370400440532013000" # pipelock:ignore IBAN
  end

  test "invalid non-Turbo create redirects instead of rendering a missing template" do
    assert_no_difference "LunchflowItem.count" do
      post lunchflow_items_url, params: {
        lunchflow_item: {
          name: "Invalid Lunchflow connection",
          api_key: ""
        }
      }
    end

    assert_redirected_to settings_providers_path
    assert_match "Api key can't be blank", flash[:alert]
  end

  # link_existing_account looks the Lunchflow account up by its upstream
  # account_id, while the shared tests post the record id, so the two are equal.
  include ProviderLinkAuthorizationTests
  provider_link_authorization_tests(
    select_url: :select_existing_account_lunchflow_items_url,
    link_url: :link_existing_account_lunchflow_items_url,
    target: ->(owner) {
      owner.family.accounts.create!(owner: owner, name: "Manual Checking", balance: 0, currency: "USD",
                                    accountable: Depository.new)
    },
    provider_account: -> {
      id = SecureRandom.uuid
      lunchflow_items(:one).lunchflow_accounts.create!(id: id, account_id: id, name: "Lunchflow Checking",
                                                       currency: "USD")
    },
    provider_param: :lunchflow_account_id,
    params: -> { { lunchflow_item_id: lunchflow_items(:one).id } },
    prepare: -> {
      accounts = lunchflow_items(:one).lunchflow_accounts.reload.map do |lunchflow_account|
        { id: lunchflow_account.account_id, name: lunchflow_account.name, currency: "USD" }
      end
      Provider::Lunchflow.stubs(:new).returns(stub(get_accounts: { accounts: accounts }))
    },
    refused_as_missing: "lunchflow_items"
  )

  test "complete_account_setup's stream lists only the manual accounts the viewer can access" do
    own, shared, private_account = create_manual_accounts_for_scope_test

    lunchflow_account = lunchflow_accounts(:investment_account)

    post complete_account_setup_lunchflow_item_url(lunchflow_items(:one)),
         params: { account_types: { lunchflow_account.id => "Investment" } },
         headers: { "Turbo-Frame" => "modal" }

    assert_turbo_stream action: "update", target: "manual-accounts"
    assert_includes response.body, own.name
    assert_includes response.body, shared.name
    assert_not_includes response.body, private_account.name
  end

  private
    def stub_lunchflow_accounts(accounts)
      provider = mock("lunchflow_provider")
      provider.stubs(:get_accounts).returns(accounts: accounts)
      LunchflowItem.any_instance.stubs(:lunchflow_provider).returns(provider)
    end

    # The #manual-accounts list rebuilt in this response must match /accounts
    # for the viewer: their own manual accounts and those shared with them,
    # never a member's account that was not shared.
    def create_manual_accounts_for_scope_test
      admin = users(:family_admin)
      member = users(:family_member)
      build = ->(name, owner) {
        Account.create!(family: families(:dylan_family), owner: owner, name: name, currency: "USD", balance: 0,
                        accountable: Depository.create!(subtype: "checking"))
      }
      own = build.call("Admin Own Manual Marker", admin)
      shared = build.call("Member Shared Manual Marker", member)
      shared.account_shares.create!(user: admin, permission: "read_only")
      private_account = build.call("Member Private Manual Marker", member)
      [ own, shared, private_account ]
    end
end
