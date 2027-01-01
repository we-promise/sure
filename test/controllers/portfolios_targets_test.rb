require "test_helper"

class PortfoliosTargetsTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:empty) # USD
    enable_preview(@user)
    sign_in @user
    ensure_tailwind_build
  end

  test "with no targets the section shows the set-targets prompt and no table" do
    hold equity: 70_000, fixed_income: 30_000

    get portfolio_path

    assert_select "#portfolio-targets", text: /#{I18n.t("portfolios.targets.prompt")}/
    assert_select "#portfolio-targets a[data-turbo-frame=modal][href=?]", edit_allocation_targets_portfolio_path, text: I18n.t("portfolios.targets.set")
    assert_select "#portfolio-targets-drift", count: 0
  end

  test "once targets are saved the section shows each class against its target" do
    hold equity: 70_000, fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40

    get portfolio_path

    assert_equal({ "equity" => [ "Equity Overweight Target 60.00%", "60.00%", "70.00%", "+10.00 pts +$10,000.00" ],
                   "fixed_income" => [ "Fixed income Underweight Target 40.00%", "40.00%", "30.00%", "-10.00 pts -$10,000.00" ] }, drift_rows)
    assert_select "#portfolio-targets a[href=?]", edit_allocation_targets_portfolio_path, text: I18n.t("portfolios.targets.edit")
    assert_no_match I18n.t("portfolios.targets.prompt"), response.body
    assert_select "#portfolio-targets-unclassified", count: 0
  end

  test "a class within the band is in band, and one exactly on target has no sign" do
    hold equity: 62_000, fixed_income: 38_000
    save_targets equity: 60, fixed_income: 40
    get portfolio_path
    assert_equal [ "Equity In band Target 60.00%", "Fixed income In band Target 40.00%" ], drift_rows.values.map(&:first)

    save_targets equity: 62, fixed_income: 38
    get portfolio_path
    assert_equal [ "0.00 pts $0.00" ], drift_rows.values.map(&:last).uniq
  end

  # Cash with no target is a class at 0%.
  test "a held class with no target has a row at 0%" do
    hold equity: 95_000, cash: 5_000
    save_targets equity: 100

    get portfolio_path

    assert_equal [ "Liquidity In band Target 0.00%", "0.00%", "5.00%", "+5.00 pts +$5,000.00" ], drift_rows["liquidity"]
  end

  test "an unclassified holding is left out of the rows and named on the not-classified line" do
    hold equity: 60_000, fixed_income: 20_000, unclassified: 20_000
    save_targets equity: 60, fixed_income: 40

    get portfolio_path

    assert_equal %w[75.00% 25.00%], drift_rows.values_at("equity", "fixed_income").map(&:third)
    assert_equal "$20,000.00 (20.0%) not classified, not counted", css_select("#portfolio-targets-unclassified").text.squish
  end

  test "a portfolio with nothing classified says so instead of showing drift" do
    hold unclassified: 50_000
    save_targets equity: 60, fixed_income: 40

    get portfolio_path

    assert_select "#portfolio-targets-drift", count: 0
    assert_select "#portfolio-targets", text: /#{Regexp.escape(I18n.t("portfolios.targets.nothing_classified"))}/
    assert_select "#portfolio-targets-unclassified", text: /\(100\.0%\)/
  end

  # The unclassified share is taken over what converts, so it is left out too.
  test "a missing rate is named and no drift is shown" do
    ExchangeRate.stubs(:provider).returns(nil)
    hold equity: 60_000, unclassified: 40_000
    hold currency: "ZAR", equity: 10_000
    save_targets equity: 60, fixed_income: 40

    get portfolio_path

    assert_select "#portfolio-targets", text: /#{Regexp.escape(I18n.t("portfolios.targets.missing_rates_body", currencies: "ZAR", currency: "USD"))}/
    assert_select "#portfolio-targets-drift", count: 0
    assert_select "#portfolio-targets-unclassified", count: 0
    assert_no_match I18n.t("portfolios.targets.nothing_classified"), response.body
  end

  test "a filtered page still shows the whole portfolio's drift and says so" do
    hold equity: 70_000
    bonds = hold fixed_income: 30_000
    save_targets equity: 60, fixed_income: 40
    note = I18n.t("portfolios.targets.whole_portfolio")

    get portfolio_path
    whole = drift_rows
    assert_equal "70.00%", whole["equity"].third
    assert_no_match note, response.body

    get portfolio_path(account_id: bonds.id)
    assert_equal whole, drift_rows
    assert_select "#portfolio-targets", text: /#{Regexp.escape(note)}/
  end

  test "a filtered page with no targets says they cover the whole portfolio" do
    account = hold equity: 70_000

    get portfolio_path(account_id: account.id)

    assert_select "#portfolio-targets", text: /#{Regexp.escape(I18n.t("portfolios.targets.whole_portfolio"))}/
  end

  test "the form offers every asset class, the band and the presets, filled with what is saved" do
    get edit_allocation_targets_portfolio_path
    assert_response :success
    assert_equal Security::ASSET_CLASSES.index_with(nil), form_weights
    assert_select "input[name='allocation_targets[band]'][value='5']"
    assert_equal Portfolio::AllocationTargets::PRESETS.keys, css_select("[role=option]").map { |option| option["data-value"].to_s }

    save_targets equity: "60.5", fixed_income: "39.5", band: 3
    get edit_allocation_targets_portfolio_path
    assert_equal({ "equity" => "60.5", "fixed_income" => "39.5" }, form_weights.compact)
    assert_select "input[name='allocation_targets[band]'][value='3']"
  end

  test "update_allocation_targets saves the targets, leaving a blank class out" do
    patch_targets({ equity: "60", fixed_income: "40", commodity: "" }, band: "2.5")

    assert_redirected_to portfolio_path
    assert_equal I18n.t("portfolios.update_allocation_targets.success"), flash[:notice]
    assert_equal({ "grouping" => "asset_class", "band" => "2.5", "weights" => { "equity" => 60, "fixed_income" => 40 } }, stored)
  end

  # The form is in the modal frame, where a plain redirect would load the page
  # into the frame.
  test "a save from the modal goes back to the page it was opened on" do
    page = portfolio_url(account_id: "some-account")

    patch_targets({ equity: 100 }, headers: { "Turbo-Frame" => "modal", "Referer" => page })

    assert_response :success
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", page

    patch_targets({ equity: 100 }, headers: { "Turbo-Frame" => "modal", "Referer" => "https://elsewhere.example/" })
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", portfolio_path
  end

  # Opened in a tab of its own, the form is its own referer.
  test "a save from the form's own page goes to the portfolio, not back to the form" do
    patch_targets({ equity: 100 }, headers: { "Turbo-Frame" => "modal", "Referer" => edit_allocation_targets_portfolio_url(locale: "en") })

    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", portfolio_path
  end

  # Written out in full, either number has more digits than a request has time for.
  test "a weight with an extreme exponent is refused as unreadable" do
    [ "1e300", "1e-300" ].each do |weight|
      patch_targets({ equity: 100, fixed_income: weight })

      assert_response :unprocessable_entity
      assert_nil form_weights["fixed_income"], weight
      assert_nil stored
    end
  end

  test "weights that sum to 100 are stored, and just below or above are refused" do
    { "39.99" => "99.99", "40.01" => "100.01" }.each do |fixed_income, total|
      patch_targets({ equity: 60, fixed_income: fixed_income })

      assert_response :unprocessable_entity
      assert_select "[role=alert]", text: /must add up to 100, not #{total}/
      assert_equal({ "equity" => "60", "fixed_income" => fixed_income }, form_weights.compact)
      assert_nil stored, "#{total} must not be stored"
    end

    patch_targets({ equity: "60.01", fixed_income: "39.99" })
    assert_equal({ "equity" => "60.01", "fixed_income" => "39.99" }, stored["weights"])
  end

  test "refused targets leave the saved ones alone" do
    save_targets equity: 60, fixed_income: 40
    before = stored

    [
      [ { equity: 90 }, 5 ],
      [ { equity: 110, fixed_income: -10 }, 5 ],
      [ { equity: "abc", fixed_income: 100 }, 5 ],
      [ { equity: 60, fixed_income: 40, gold: 0 }, 5 ],
      [ { equity: [ 100 ] }, 5 ],
      [ {}, 5 ],
      [ "equity", 5 ],
      [ { equity: 100 }, "" ],
      [ { equity: 100 }, "50.01" ],
      [ { equity: 100 }, "-0.01" ]
    ].each do |weights, band|
      patch_targets(weights, band: band)

      assert_response :unprocessable_entity, "#{weights.inspect}, band #{band.inspect}"
      assert_equal before, stored
    end
  end

  test "a request without targets is refused and stores nothing" do
    [ {}, { allocation_targets: "equity" }, { allocation_targets: { weights: { equity: 100 } } } ].each do |params|
      patch update_allocation_targets_portfolio_path, params: params

      assert_includes [ 400, 422 ], response.status, params.inspect
      assert_nil stored
    end
  end

  test "users without preview access are redirected and nothing is stored" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get edit_allocation_targets_portfolio_path
    assert_redirected_to root_path

    patch_targets({ equity: 100 })
    assert_redirected_to root_path
    assert_nil stored
  end

  # Targets live in the user's own preferences, like the section order, so a
  # guest sets their own and nobody else's.
  test "a guest saves their own targets and nobody else's" do
    others = User.where.not(id: users(:intro_user).id).index_with(&:preferences)
    enable_preview(users(:intro_user))
    sign_in users(:intro_user)

    patch_targets({ equity: 100 })

    assert_equal({ "equity" => 100 }, users(:intro_user).reload.portfolio_allocation_targets["weights"])
    others.each { |user, preferences| assert_equal [ user.email, preferences ], [ user.email, user.reload.preferences ] }
  end

  private
    def enable_preview(user)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    end

    def patch_targets(weights, band: 5, headers: {})
      patch update_allocation_targets_portfolio_path, params: { allocation_targets: { weights: weights, band: band } }, headers: headers
    end

    def save_targets(band: 5, **weights)
      assert Portfolio::AllocationTargets.new(weights: weights, band: band).save_for(@user)
    end

    def stored
      @user.reload.portfolio_allocation_targets
    end

    # { asset class => value } of the form's weight inputs, nil when empty.
    def form_weights
      css_select("input[data-allocation-preset-target=weight]").to_h { |input| [ input["data-asset-class"], input["value"].presence ] }
    end

    # { asset class => its cells' text }
    def drift_rows
      css_select("#portfolio-targets-drift tr[data-portfolio-target]").to_h do |row|
        [ row["data-portfolio-target"], row.css("th, td").map { |cell| cell.text.squish } ]
      end
    end

    # One account holding a position per class given, plus `cash`.
    def hold(currency: "USD", cash: 0, **amounts)
      account = @user.family.accounts.create!(name: "Broker #{SecureRandom.hex(3)}", balance: amounts.values.sum + cash, cash_balance: cash,
                                              currency: currency, accountable: Investment.new, owner: @user)
      amounts.each do |asset_class, amount|
        security = Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true,
                                    asset_class: (asset_class.to_s unless asset_class == :unclassified))
        account.holdings.create!(security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: currency)
      end
      account
    end
end
