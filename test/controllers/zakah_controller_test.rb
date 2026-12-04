require "test_helper"

class ZakahControllerTest < ActionDispatch::IntegrationTest
  include BalanceTestHelper

  setup do
    # Fixture balance rows set only `balance`; their end_balance reads 0.
    Balance.delete_all
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "redirects users without preview access, even with zakah on" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get zakah_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "the preview gate runs before the zakah gate" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => false)

    get zakah_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "redirects preview users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get zakah_path

    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]
  end

  test "renders the six steps in order for preview users with zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get zakah_path

    assert_response :success
    assert_select "h1", text: I18n.t("zakah.show.title")
    assert_select "header span[title=?]", I18n.t("shared.preview")
    assert_equal %w[assets total debts nisab hawl result], css_select("[data-zakah-step]").map { |step| step["data-zakah-step"] }
    assert_select "[data-zakah-step]", text: /#{Regexp.escape(I18n.t("zakah.gaps.not_built"))}/, count: 3
    assert_select ".translation_missing", count: 0
    [ edit_zakah_accounts_path, edit_zakah_debts_path, edit_zakah_hawl_path ].each do |path|
      assert_select "a[href=?][data-turbo-frame=modal]", path
    end
    assert_select "[data-zakah-step=debts] a[href=?][target=_blank]", "https://www.islamweb.net/ar/fatwa/119873/"
    assert_select "[data-zakah-step=total] a[href=?]", "https://www.islamweb.net/en/fatwa/401332/"
  end

  test "steps 1 and 2 show the ticked accounts and their total" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:depository), included: true)
    create_balance(account: accounts(:depository), date: Date.current, balance: 5000)

    get zakah_path

    assert_select "[data-zakah-step=assets]", text: /Checking Account/
    assert_select "[data-zakah-step=assets]", text: /\$5,000\.00/
    assert_select "[data-zakah-step=total]", text: /\$5,000\.00/
    assert_select "[data-zakah-step=assets] a[href=?]", "https://www.islamweb.net/en/fatwa/89755/"
    assert_select "[data-zakah-step=assets]", text: /#{Regexp.escape(I18n.t("zakah.assets.interest_note"))}/
  end

  test "step 1 asks for missing kinds" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:investment), included: true)
    create_balance(account: accounts(:investment), date: Date.current, balance: 10000, cash_balance: 5000)

    get zakah_path

    assert_select "[data-zakah-step=assets]", text: /#{Regexp.escape(I18n.t("zakah.needs_answers.kinds", count: 1))}/
    assert_select "[data-zakah-step=assets] a[href=?][data-turbo-frame=modal]", edit_zakah_accounts_path, minimum: 2
  end

  test "step 3 shows the debts, the surplus set against them and the amount deducted" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:depository), included: true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:credit_card), included: true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:vehicle), included: true, debt_offset: "surplus")
    create_balance(account: accounts(:depository), date: Date.current, balance: 20_000)
    create_balance(account: accounts(:credit_card), date: Date.current, balance: 15_000)
    create_balance(account: accounts(:vehicle), date: Date.current, balance: 10_000)

    get zakah_path

    step = "[data-zakah-step=debts]"
    assert_select step, text: /#{Regexp.escape(accounts(:credit_card).name)}/
    assert_select step, text: /#{Regexp.escape(accounts(:vehicle).name)}/
    assert_select step, text: /\$15,000\.00/
    assert_select step, text: /\$10,000\.00/
    assert_select step, text: /\$5,000\.00/
    assert_select step, text: /#{Regexp.escape(ERB::Util.html_escape(I18n.t("zakah.debts.interest_owed_note")))}|#{Regexp.escape(I18n.t("zakah.debts.interest_owed_note"))}/
    assert_select "#{step} a[href=?]", "https://www.islamweb.net/ar/fatwa/137557/"
  end

  test "step 1 asks for personal need or surplus when there is debt" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:vehicle), included: true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:credit_card), included: true)
    create_balance(account: accounts(:vehicle), date: Date.current, balance: 18_000)
    create_balance(account: accounts(:credit_card), date: Date.current, balance: 1000)

    get zakah_path

    assert_select "[data-zakah-step=assets]", text: /#{Regexp.escape(I18n.t("zakah.needs_answers.offsets", count: 1))}/
    assert_select "[data-zakah-step=assets] a[href=?][data-turbo-frame=modal]", edit_zakah_debts_path
  end

  test "step 3 lists an overdraft as money owed" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    ZakahAccountSetting.create!(user: @user, account: accounts(:depository), included: true)
    create_balance(account: accounts(:depository), date: Date.current, balance: -200)

    get zakah_path

    step = "[data-zakah-step=debts]"
    assert_select step, text: /#{Regexp.escape(accounts(:depository).name)}/
    assert_select step, text: /#{Regexp.escape(I18n.t("zakah.treatments.overdrawn"))}/
    assert_select step, text: /\$200\.00/
    assert_select step, text: /#{Regexp.escape(I18n.t("zakah.debts.empty"))}/, count: 0
  end

  test "with no accounts chosen the total says so" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get zakah_path

    assert_select "[data-zakah-step=total]", text: /#{Regexp.escape(I18n.t("zakah.gaps.no_accounts_chosen"))}/
  end

  test "a completed hawl values wealth and nisab on its anniversary" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    anniversary = 10.days.ago.to_date
    Zakah::Hawl.any_instance.stubs(:status).returns(hawl_status(complete: true, anniversary_on: anniversary))
    Zakah::NetWealth.any_instance.expects(:on).with(anniversary).returns(breakdown(10_000))
    Zakah::Nisab.any_instance.expects(:on).with(anniversary).returns(nisab(5_000))

    get zakah_path

    assert_response :success
    assert_select "[data-zakah-step=result]", text: /\$250\.00/
    assert_select "[data-zakah-step=result]",
                  text: /#{Regexp.escape(I18n.t("zakah.result.valued_on", date: I18n.l(anniversary, format: :long)))}/
  end

  test "a pending hawl values today and says when the hawl completes" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    anniversary = 20.days.from_now.to_date
    Zakah::Hawl.any_instance.stubs(:status).returns(hawl_status(complete: false, anniversary_on: anniversary))
    Zakah::NetWealth.any_instance.expects(:on).with(Date.current).returns(breakdown(10_000))
    Zakah::Nisab.any_instance.expects(:on).with(Date.current).returns(nisab(5_000))

    get zakah_path

    assert_response :success
    assert_select "[data-zakah-step=result]",
                  text: /#{Regexp.escape(I18n.t("zakah.result.hawl_pending", date: I18n.l(anniversary, format: :long)))}/
    assert_select "[data-zakah-step=result]", text: /\$/, count: 0
  end

  test "reading the page creates no zakah setting" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    assert_no_difference("ZakahSetting.count") { get zakah_path }

    assert_response :success
  end

  test "the nav has no Zakah entry without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get root_path

    assert_response :success
    assert_select "a[href=?]", zakah_path, count: 0
  end

  test "the nav has no Zakah entry until zakah is turned on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get root_path

    assert_response :success
    assert_select "a[href=?]", zakah_path, count: 0
  end

  test "the nav shows Zakah under Portfolio, desktop only, with the preview dot" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get root_path

    assert_response :success
    desktop = css_select("nav > ul > li > a").map { |link| link["href"] }
    assert_includes desktop.each_cons(2).to_a, [ portfolio_path, zakah_path ]
    assert_select "nav > ul > li > a[href=?]", zakah_path do
      assert_select "p", text: I18n.t("layouts.application.nav.zakah")
      assert_select "span[role=img][title=?]", I18n.t("shared.preview")
    end
    assert_select "nav[data-viewport-target=bottomNav] a[href=?]", zakah_path, count: 0
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end

    def hawl_status(complete:, anniversary_on:)
      Zakah::Hawl::Status.new(found_start_on: anniversary_on - 354, confirmed_start_on: anniversary_on - 354,
                              anniversary_on: anniversary_on, complete: complete, gaps: [])
    end

    def breakdown(zakatable_total)
      zero = Money.new(0, "USD")
      Zakah::NetWealth::Breakdown.new(lines: [], zakatable_total: Money.new(zakatable_total, "USD"),
                                      eligible_debt: zero, surplus_assets: zero,
                                      earned_interest: zero, interest_owed: zero, gaps: [])
    end

    def nisab(threshold)
      Zakah::Nisab::Value.new(threshold: Money.new(threshold, "USD"), basis: :silver,
                              gold: Money.new(threshold * 2, "USD"), silver: Money.new(threshold, "USD"),
                              gold_quote_on: Date.current, silver_quote_on: Date.current, gaps: [])
    end
end
