require "test_helper"

# The classification is on the security, which every family on the server
# shares, so the form is for self-hosted instances only.
class HoldingsClassificationTest < ActionDispatch::IntegrationTest
  include ProviderTestHelper

  VALUES = { asset_class: "fixed_income", asset_sub_class: "bond", sector: "Government", region: "europe" }.freeze

  setup do
    sign_in users(:family_admin)
    @holding = holdings(:one)
    @security = @holding.security
    @security.update_columns(asset_class: "equity", asset_sub_class: "stock", sector: "Technology", industry: "Phones",
                             region: "north_america", classification_source: "provider", classification_locked: false)
  end

  test "saving on a self-hosted instance stores the values as manual and locks them" do
    with_self_hosting { save_classification }

    assert_equal VALUES, stored
    assert_equal "manual", @security.classification_source
    assert @security.classification_locked?
    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("securities.classification.saved"), flash[:notice]
  end

  test "saving from the drawer visits the holdings tab" do
    with_self_hosting { save_classification(VALUES, as: :turbo_stream) }

    assert_select "turbo-stream[action=redirect][target=?]", account_path(@holding.account, tab: "holdings")
  end

  test "a managed instance shows no form and refuses to save or reset" do
    classify(@security)

    get holding_path(@holding)
    assert_response :success
    assert_form count: 0
    assert_reset count: 0

    save_classification(VALUES.merge(asset_class: "commodity"))
    assert_response :forbidden
    reset_classification
    assert_response :forbidden

    assert_equal VALUES, stored
    assert @security.classification_locked?
  end

  test "a provider does not replace a manual classification" do
    with_self_hosting { save_classification }

    import_from_provider

    assert_equal VALUES, stored
    assert_equal "manual", @security.classification_source
  end

  test "a reset releases the lock, so a provider that was asked before fills it in again" do
    # With a name and a logo stored, only the classification is left to ask for.
    @security.update_columns(classification_fetched_at: 1.day.ago, classification_fetched_from: "twelve_data",
                             name: "Apple", logo_url: "https://example.com/logo.png", country_code: "US", offline: false)
    with_self_hosting do
      save_classification
      reset_classification
    end

    # The region goes back to the one the listing country gives.
    assert_equal({ asset_class: nil, asset_sub_class: nil, sector: nil, region: "north_america" }, stored)
    assert_nil @security.industry
    assert_nil @security.classification_source
    assert_not @security.classification_locked?

    import_from_provider

    assert_equal({ asset_class: "equity", asset_sub_class: "stock", sector: "Healthcare", region: "north_america" }, stored)
    assert_equal "Biotech", @security.industry
    assert_equal "provider", @security.classification_source
  end

  test "a reset leaves a classification nobody locked alone" do
    before = stored

    with_self_hosting { reset_classification }

    assert_equal before, stored
    assert_equal "provider", @security.classification_source
  end

  test "a value outside the vocabulary is refused and changes nothing" do
    before = stored

    with_self_hosting do
      { asset_class: "nonsense", asset_sub_class: "nonsense", region: "atlantis" }.each do |field, value|
        save_classification(VALUES.merge(field => value))

        assert_redirected_to account_path(@holding.account, tab: "holdings")
        assert_predicate flash[:alert], :present?, field
        assert_nil flash[:notice], field
        assert_equal before, stored, field
        assert_not @security.classification_locked?, field
      end
    end
  end

  test "a blank field clears the value" do
    with_self_hosting { save_classification({ asset_class: "equity", asset_sub_class: "", sector: "  ", region: "" }) }

    assert_equal I18n.t("securities.classification.saved"), flash[:notice]
    assert_equal({ asset_class: "equity", asset_sub_class: nil, sector: nil, region: nil }, stored)
  end

  test "a stale drawer changes only the fields its member changed" do
    shown = stored
    @security.update_columns(sector: "Set by someone else", region: "europe")

    with_self_hosting { save_classification(shown.merge(region: "asia_pacific"), previous: shown) }

    assert_equal({ asset_class: "equity", asset_sub_class: "stock", sector: "Set by someone else", region: "asia_pacific" }, stored)
  end

  test "the asset class and sub-class are saved as the pair the drawer showed" do
    shown = stored
    @security.update_columns(asset_class: "commodity", asset_sub_class: "commodity")

    with_self_hosting { save_classification(shown.merge(asset_sub_class: "private_equity"), previous: shown) }

    assert_equal %w[equity private_equity], stored.values_at(:asset_class, :asset_sub_class)
  end

  test "changing the asset class drops the sub-class left from the old one, unless it is a fund" do
    { "stock" => nil, "etf" => "etf", "mutual_fund" => "mutual_fund" }.each do |sub_class, kept|
      @security.update_columns(asset_class: "equity", asset_sub_class: sub_class)

      with_self_hosting { save_classification(stored.merge(asset_class: "fixed_income")) }

      assert_equal [ "fixed_income", kept ], stored.values_at(:asset_class, :asset_sub_class), sub_class
    end
  end

  test "a sub-class picked with the asset class is kept" do
    with_self_hosting { save_classification(stored.merge(asset_class: "real_estate", asset_sub_class: "real_estate")) }

    assert_equal %w[real_estate real_estate], stored.values_at(:asset_class, :asset_sub_class)
  end

  test "a save without an asset class is refused and locks nothing" do
    { asset_class: "equity", asset_sub_class: "stock", sector: nil, region: nil }.then do |row|
      [ row, row.transform_values { nil } ].each do |current|
        @security.update_columns(current)

        with_self_hosting { save_classification(current.merge(asset_class: "", region: "europe")) }

        assert_equal "Asset class can't be blank", flash[:alert]
        assert_equal current, stored
        assert_not @security.classification_locked?
      end
    end
  end

  test "a sector is refused above 255 characters or with a NUL" do
    before = stored

    with_self_hosting do
      [ "a" * 256, "Tech\0nology" ].each do |sector|
        save_classification(before.merge(sector: sector))
        assert_match(/\ASector/, flash[:alert])
        assert_equal before, stored
      end

      save_classification(before.merge(sector: "a" * 255))
      assert_equal "a" * 255, stored[:sector]
    end
  end

  test "a security that breaks an unrelated rule can still be saved and reset" do
    @security.update_columns(price_provider: "removed_provider")
    assert_not @security.reload.valid?, "precondition: the price provider is not one the app knows"

    with_self_hosting do
      save_classification
      assert_equal VALUES, stored

      reset_classification
      assert_nil stored[:asset_class]
      assert_not @security.classification_locked?
    end
  end

  test "a reset lets the defaults answer for a cash security" do
    classify(@security)
    @security.update_columns(kind: "cash")

    with_self_hosting { reset_classification }

    assert_equal %w[liquidity cash], stored.values_at(:asset_class, :asset_sub_class)
    assert_equal "default", @security.classification_source
  end

  test "a reset lets the defaults answer for a crypto or cash security marked as a fund" do
    {
      { exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC } => %w[alternative_investment cryptocurrency],
      { exchange_operating_mic: nil, kind: "cash" } => %w[liquidity cash]
    }.each do |columns, defaults|
      classify(@security)
      @security.update_columns(asset_sub_class: "etf", **columns)

      with_self_hosting { reset_classification }

      assert_equal defaults, stored.values_at(:asset_class, :asset_sub_class)
      assert_equal "default", @security.classification_source
    end
  end

  test "changing to a fund drops the region the listing country gave" do
    @security.update_columns(country_code: "US", region: "north_america")

    with_self_hosting { save_classification(stored.merge(asset_sub_class: "etf")) }

    assert_equal({ asset_class: "equity", asset_sub_class: "etf", sector: "Technology", region: nil }, stored)
  end

  test "changing to a fund keeps a region that did not come from the listing country" do
    @security.update_columns(country_code: "US", region: "europe")

    with_self_hosting { save_classification(stored.merge(asset_sub_class: "etf")) }

    assert_equal "europe", stored[:region]
  end

  test "changing to a fund keeps a region that matches a country which is only a search hint" do
    @security.update_columns(country_code: "DE", country_source: "user_hint", region: "europe", offline: true)

    with_self_hosting { save_classification(stored.merge(asset_sub_class: "etf")) }

    assert_equal "europe", stored[:region]
  end

  test "changing to a fund drops the listing country's region after the security went offline" do
    @security.update_columns(country_code: "US", region: "north_america", offline: true, offline_reason: "health_check_failed")

    with_self_hosting { save_classification(stored.merge(asset_sub_class: "etf")) }

    assert_nil stored[:region]
  end

  test "a region picked while changing to a fund replaces the one the listing country gave" do
    @security.update_columns(country_code: "US", region: "north_america")

    with_self_hosting { save_classification(stored.merge(asset_sub_class: "etf", region: "europe")) }

    assert_equal "europe", stored[:region]
  end

  test "a fund keeps the region its member chose, on that save and the next" do
    @security.update_columns(country_code: "US", region: nil)

    with_self_hosting do
      save_classification(stored.merge(asset_sub_class: "etf", region: "north_america"))
      assert_equal "north_america", stored[:region]

      save_classification(stored.merge(sector: "Broad market"))
      assert_equal "north_america", stored[:region]
    end
  end

  test "a reset promises a refill only when the security's provider classifies" do
    [ [ true, false, "reset_done", "reset_confirm_body" ],
      [ false, false, "reset_done_no_provider", "reset_confirm_body_no_provider" ],
      [ true, true, "reset_done_no_provider", "reset_confirm_body_no_provider" ] ].each do |classifies, offline, done, confirm|
      Security.any_instance.stubs(:price_data_provider).returns(capable_provider(classification: classifies))
      @security.update_columns(offline: offline)
      classify(@security)

      with_self_hosting do
        get holding_path(@holding)
        assert_includes CGI.unescapeHTML(response.body), I18n.t("securities.classification.#{confirm}")

        reset_classification
        assert_equal I18n.t("securities.classification.#{done}"), flash[:notice]
      end
    end
  end

  test "a reset promises nothing when no provider is configured" do
    Security.any_instance.stubs(:price_data_provider).returns(nil)
    classify(@security)

    with_self_hosting { reset_classification }

    assert_equal I18n.t("securities.classification.reset_done_no_provider"), flash[:notice]
  end

  test "a cash position has no form, and a save for one is refused" do
    @security.update_columns(kind: "cash", asset_class: "liquidity", asset_sub_class: "cash", classification_source: "default")
    before = stored

    with_self_hosting do
      get holding_path(@holding)
      assert_response :success
      assert_form count: 0

      save_classification
    end

    assert_equal I18n.t("securities.classification.cash_refused"), flash[:alert]
    assert_equal before, stored
    assert_not @security.classification_locked?
  end

  test "correcting a fund to a stock takes the region its listing country gives" do
    { {} => "north_america", { offline: true } => nil, { country_source: "user_hint", exchange_operating_mic: nil } => nil }.each do |columns, region|
      @security.update_columns(asset_sub_class: "etf", region: nil, country_code: "US", country_source: nil, offline: false, **columns)

      with_self_hosting { save_classification(stored.merge(asset_sub_class: "stock")) }

      assert_equal [ "stock", region ], stored.values_at(:asset_sub_class, :region), columns
    end
  end

  test "a blank region is left alone when a fund stays one, was never one, or its region was cleared by hand" do
    [ [ "etf", nil, { asset_sub_class: "mutual_fund" } ],
      [ "stock", nil, { sector: "Energy" } ],
      [ "etf", "north_america", { asset_sub_class: "stock", region: "" } ] ].each do |sub_class, region, edit|
      @security.update_columns(asset_sub_class: sub_class, region: region, country_code: "US", offline: false)

      with_self_hosting { save_classification(stored.merge(edit)) }

      assert_nil stored[:region], edit
    end
  end

  test "a fund corrected to a stock keeps the region it has" do
    @security.update_columns(asset_sub_class: "etf", region: "europe", country_code: "US", offline: false)

    with_self_hosting { save_classification(stored.merge(asset_sub_class: "stock")) }

    assert_equal "europe", stored[:region]
  end

  test "a reset fund does not take the region of its listing country, then or on a later save" do
    %w[etf mutual_fund].each do |sub_class|
      classify(@security)
      @security.update_columns(asset_sub_class: sub_class, country_code: "US", offline: false)

      with_self_hosting { reset_classification }
      @security.reload.update!(name: "Renamed #{sub_class}")

      assert_equal({ asset_class: nil, asset_sub_class: sub_class, sector: nil, region: nil }, stored)
      assert_not @security.classification_locked?
    end
  end

  test "a save or reset is refused when the holding is given another security after it was loaded" do
    other = securities(:msft)
    classify(@security)
    before = @security.reload.attributes
    remap = -> { @holding.update_columns(security_id: other.id) }

    with_self_hosting do
      [ -> { save_classification(VALUES.merge(asset_class: "commodity")) }, -> { reset_classification } ].each do |request|
        @holding.update_columns(security_id: @security.id)
        after_query(/FROM "holdings"/, remap) { request.call }

        assert_equal I18n.t("securities.classification.security_changed"), flash[:alert]
        assert_equal before, @security.reload.attributes
      end
    end
  end

  test "a save or reset for a security the holding no longer has is refused with a message" do
    other = securities(:msft)
    classify(other)
    @holding.update_columns(security_id: other.id)

    with_self_hosting do
      [ -> { save_classification(VALUES.merge(asset_class: "commodity")) }, -> { reset_classification } ].each do |request|
        request.call

        assert_equal I18n.t("securities.classification.security_changed"), flash[:alert]
        assert_nil flash[:notice]
        assert_equal "fixed_income", other.reload.asset_class
        assert other.classification_locked?
      end
    end
  end

  test "an incomplete request is refused" do
    complete = { id: @security.id, **VALUES, previous: VALUES }
    with_self_hosting do
      complete.each_key do |key|
        patch classification_holding_path(@holding), params: { security: complete.except(key) }
        assert_response :bad_request, key
      end
      post reset_classification_holding_path(@holding)
      assert_response :bad_request
    end

    assert_equal "equity", stored[:asset_class]
  end

  test "members without write access see no form and can neither save nor reset" do
    classify(@security)
    member = family_guest

    %w[read_only read_write].each do |permission|
      @holding.account.unshare_with!(member)
      @holding.account.share_with!(member, permission: permission)
      sign_in member

      with_self_hosting do
        get holding_path(@holding)
        assert_response :success
        assert_form count: 0
        assert_reset count: 0

        [ -> { save_classification(VALUES.merge(asset_class: "commodity")) }, -> { reset_classification } ].each do |request|
          request.call
          assert_equal I18n.t("accounts.not_authorized"), flash[:alert], permission
        end
      end
      assert_equal VALUES, stored, permission
      assert @security.classification_locked?, permission
    end
  end

  test "a member with full control can classify" do
    member = family_guest
    @holding.account.unshare_with!(member)
    @holding.account.share_with!(member, permission: "full_control")
    sign_in member

    with_self_hosting do
      get holding_path(@holding)
      assert_form count: 1
      save_classification
    end

    assert_equal VALUES, stored
  end

  test "another family cannot reach the holding" do
    classify(@security)
    sign_in users(:empty)

    with_self_hosting do
      save_classification(VALUES.merge(asset_class: "commodity"))
      assert_response :not_found
      reset_classification
      assert_response :not_found
    end

    assert_equal VALUES, stored
  end

  test "the form shows the stored values, and says who else the change affects" do
    with_self_hosting { get holding_path(@holding) }

    assert_form count: 1
    form = css_select("form[action='#{classification_holding_path(@holding)}']").first
    selected = %w[asset_class asset_sub_class region].index_with { |field| form.at_css("[name='security[#{field}]'] option[selected]")["value"] }
    assert_equal({ "asset_class" => "equity", "asset_sub_class" => "stock", "region" => "north_america" }, selected)
    assert_equal "Technology", form.at_css("[name='security[sector]']")["value"]
    assert_equal @security.id, form.at_css("[name='security[id]']")["value"]
    assert_equal "255", form.at_css("[name='security[sector]']")["maxlength"]
    assert form.at_css("[name='security[asset_class]']").key?("required")
    assert_equal stored, stored.keys.index_with { |field| form.at_css("[name='security[previous][#{field}]']")["value"] }
    assert_includes form.text, I18n.t("securities.classification.shared_note")
  end

  test "the reset is offered only for a locked classification" do
    with_self_hosting do
      get holding_path(@holding)
      assert_reset count: 0

      save_classification
      get holding_path(@holding)
      assert_reset count: 1
    end
  end

  private
    # What the drawer sends: the security it showed, its fields, and the values
    # they had when it was opened.
    def save_classification(values = VALUES, previous: stored, **options)
      blank = ->(fields) { fields.transform_values { |value| value || "" } }
      params = { security: { id: @security.id, **blank.(values), previous: blank.(previous) } }
      patch classification_holding_path(@holding), params: params, **options
    end

    def classify(security)
      security.update_columns(**VALUES, classification_source: "manual", classification_locked: true)
    end

    def reset_classification
      post reset_classification_holding_path(@holding, security: { id: @security.id })
    end

    def stored
      @security.reload.slice(:asset_class, :asset_sub_class, :sector, :region).symbolize_keys
    end

    def assert_form(count:)
      assert_select "form[action=?]", classification_holding_path(@holding), count: count
    end

    def assert_reset(count:)
      assert_select "form[action^=?]", reset_classification_holding_path(@holding), count: count
    end

    # Answers as a listed stock in healthcare, whatever is stored now.
    def import_from_provider
      info = Provider::SecurityConcept::SecurityInfo.new(
        symbol: "AAPL", name: nil, links: nil, logo_url: nil, description: nil,
        kind: "Common Stock", exchange_operating_mic: "XNAS", sector: "Healthcare", industry: "Biotech"
      )
      provider = capable_provider("provider")
      provider.stubs(:class).returns(Provider::TwelveData)
      provider.stubs(:fetch_security_info).returns(provider_success_response(info))
      security = Security.find(@security.id)
      security.stubs(:price_data_provider).returns(provider)
      security.import_provider_details(include_classification: true)
    end
end
