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
    @security.classify_manually(VALUES)

    get holding_path(@holding)
    assert_response :success
    assert_form count: 0
    assert_reset count: 0

    save_classification({ asset_class: "commodity" })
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

    assert_equal I18n.t("securities.classification.reset_done"), flash[:notice]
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

  test "a save or reset for a security the holding no longer has is refused with a message" do
    other = securities(:msft)
    other.classify_manually(VALUES)
    @holding.update_columns(security_id: other.id)

    with_self_hosting do
      [ -> { save_classification({ asset_class: "commodity" }) }, -> { reset_classification } ].each do |request|
        request.call

        assert_equal I18n.t("securities.classification.security_changed"), flash[:alert]
        assert_nil flash[:notice]
        assert_equal "fixed_income", other.reload.asset_class
        assert other.classification_locked?
      end
    end
  end

  test "a request without the shown security is refused" do
    with_self_hosting do
      patch classification_holding_path(@holding), params: { security: { asset_class: "commodity" } }
      assert_response :bad_request
      post reset_classification_holding_path(@holding)
      assert_response :bad_request
    end

    assert_equal "equity", stored[:asset_class]
  end

  test "members without write access see no form and can neither save nor reset" do
    @security.classify_manually(VALUES)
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

        [ -> { save_classification({ asset_class: "commodity" }) }, -> { reset_classification } ].each do |request|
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
    @security.classify_manually(VALUES)
    sign_in users(:empty)

    with_self_hosting do
      save_classification({ asset_class: "commodity" })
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
    def save_classification(values = VALUES, **options)
      patch classification_holding_path(@holding), params: { security: { id: @security.id, **values } }, **options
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
