require "test_helper"

class Zakah::DebtsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "edit and update redirect users without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get edit_zakah_debts_path
    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]

    patch zakah_debts_path
    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "edit and update redirect preview users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get edit_zakah_debts_path
    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]

    patch zakah_debts_path
    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]
  end

  test "edit in a modal frame leaves the frame for users without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get edit_zakah_debts_path, headers: { "Turbo-Frame" => "modal" }

    assert_leaves_frame I18n.t("preview.not_enabled")
  end

  test "edit in a modal frame leaves the frame for users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get edit_zakah_debts_path, headers: { "Turbo-Frame" => "modal" }

    assert_leaves_frame I18n.t("zakah.not_enabled")
  end

  test "edit opens the form in the modal" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_debts_path, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_select "turbo-frame#modal", count: 1
    assert_select "turbo-frame#modal dialog form[action=?][data-turbo-frame=_top]", zakah_debts_path
    assert_select "turbo-frame#modal form input[name=_method][value=patch]"
  end

  test "a direct visit to edit has one modal frame" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_debts_path

    assert_response :success
    assert_select "#modal", count: 1
    assert_select "dialog form[action=?]", zakah_debts_path
  end

  test "edit asks about ticked exempt assets only" do
    enable_zakah
    tick(:vehicle)
    tick(:property, asset_kind: "not_for_resale")
    tick(:depository)
    tick(:credit_card)
    tick(:other_asset, asset_kind: "worn_jewelry", included: false)

    get edit_zakah_debts_path

    assert_select "select[name=?]", "accounts[#{accounts(:vehicle).id}][debt_offset]"
    assert_select "select[name=?]", "accounts[#{accounts(:property).id}][debt_offset]"
    [ :depository, :credit_card, :other_asset ].each do |name|
      assert_select "select[name=?]", "accounts[#{accounts(name).id}][debt_offset]", count: 0
    end
  end

  test "update saves the offset and nothing else" do
    enable_zakah
    setting = tick(:vehicle)

    patch zakah_debts_path, params: { accounts: { accounts(:vehicle).id => { debt_offset: "surplus", included: "0", asset_kind: "for_resale" } } }

    assert_redirected_to zakah_path
    assert_equal I18n.t("zakah.debts.update.saved"), flash[:notice]
    setting.reload
    assert_equal "surplus", setting.debt_offset
    assert setting.included
    assert_nil setting.asset_kind
  end

  test "update rejects any other account" do
    enable_zakah
    tick(:depository)

    patch zakah_debts_path, params: { accounts: { accounts(:depository).id => { debt_offset: "surplus" } } }
    assert_response :not_found
    assert_nil ZakahAccountSetting.find_by!(account: accounts(:depository)).debt_offset

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true, "zakah_enabled" => true))
    sign_in member
    patch zakah_debts_path, params: { accounts: { accounts(:investment).id => { debt_offset: "surplus" } } }
    assert_response :not_found
  end

  test "a madhab that doesn't set debt against surplus asks nothing" do
    enable_zakah
    tick(:vehicle)
    Zakah::Madhabs::Islamweb.any_instance.stubs(:debts).returns(Zakah::Ruling.new(value: { method: :full }, sources: []))

    get edit_zakah_debts_path
    assert_select "p", text: I18n.t("zakah.debts.edit.no_offsets")
    assert_select "select", count: 0

    patch zakah_debts_path, params: { accounts: { accounts(:vehicle).id => { debt_offset: "surplus" } } }
    assert_response :not_found
  end

  test "a share revoked while saving gives 404 and names nothing" do
    enable_zakah
    tick(:vehicle)
    invalid = ZakahAccountSetting.new(user: @user, account: accounts(:vehicle))
    invalid.errors.add(:account, :inaccessible)
    ZakahAccountSetting.any_instance.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(invalid))

    patch zakah_debts_path, params: { accounts: { accounts(:vehicle).id => { debt_offset: "surplus" } } }

    assert_response :not_found
    assert_not_includes response.body, accounts(:vehicle).name
  end

  test "an invalid answer re-renders the form" do
    enable_zakah
    tick(:vehicle)
    invalid = ZakahAccountSetting.new(user: @user, account: accounts(:vehicle))
    invalid.errors.add(:debt_offset, :inclusion)
    ZakahAccountSetting.any_instance.stubs(:update!).raises(ActiveRecord::RecordInvalid.new(invalid))

    patch zakah_debts_path, params: { accounts: { accounts(:vehicle).id => { debt_offset: "surplus" } } }

    assert_response :unprocessable_entity
    assert_includes response.body, accounts(:vehicle).name
    assert_includes response.body, ERB::Util.html_escape(invalid.errors.full_messages.to_sentence)
  end

  private
    def enable_zakah
      set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    end

    def tick(name, **attrs)
      ZakahAccountSetting.create!(user: @user, account: accounts(name), included: true, **attrs)
    end

    def assert_leaves_frame(alert)
      assert_response :success
      assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", root_path
      assert_equal alert, flash[:alert]
    end

    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
