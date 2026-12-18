require "test_helper"

class InvestmentGainsWidgetTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "defaults to the open positions, with the closed ones listed apart" do
    closed = Security.create!(ticker: "GAINS-SOLD", name: "Sold fund")
    accounts(:investment).holdings.create!(security: closed, date: 1.day.ago.to_date, qty: 1, price: 10, amount: 10, currency: "USD")

    get root_path

    assert_response :success
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.active_positions")
    assert_select "#investment-gains input[type='checkbox'][value='#{securities(:aapl).id}'][checked]"
    assert_select "#investment-gains input[type='checkbox'][value='#{closed.id}']"
    assert_select "#investment-gains input[type='checkbox'][value='#{closed.id}'][checked]", count: 0
    assert_select "#investment-gains form p", text: I18n.t("pages.dashboard.investment_gains.closed_positions")
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(closed.name)}/, count: 0
  end

  test "an empty selection charts all investments as one line" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [] })

    get root_path

    assert_response :success
    assert_select "section[data-section-key='investment_gains']"
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.all_investments")
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.all_investments"))}/
  end

  test "says when the investment accounts have nothing to chart" do
    account_ids = @user.family.accounts.where(accountable_type: "Investment").ids
    Holding.where(account_id: account_ids).delete_all
    trades = Entry.where(account_id: account_ids, entryable_type: "Trade")
    Trade.where(id: trades.select(:entryable_id)).delete_all
    trades.delete_all

    get root_path

    assert_response :success
    assert_select "#investment-gains p", text: I18n.t("pages.dashboard.investment_gains.no_positions")
  end

  test "filter form submits to the dashboard preferences with an empty fallback value" do
    get root_path

    form = "#investment-gains form[action='#{dashboard_preferences_path}']"
    assert_select "#{form} input[type='hidden'][name='preferences[investment_gains_security_ids][]'][value='']"
    assert_select "#{form} input[type='checkbox'][name='preferences[investment_gains_security_ids][]'][value='#{securities(:aapl).id}']"
  end

  test "a selection charts the total and each chosen investment, and shows the summed gain in the header" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:aapl).id ] })

    get root_path, params: { period: "last_30_days" }

    assert_response :success
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.selected_investments", count: 1)
    assert_select "#investment-gains input[type='checkbox'][value='#{securities(:aapl).id}'][checked]"
    assert_select "#investment-gains li", count: 0
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.total"))}/
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(securities(:aapl).name)}/

    widget = @user.family.investment_statement(user: @user).gains_widget(
      period: Period.from_key("last_30_days"), security_ids: [ securities(:aapl).id ]
    )
    assert widget.headline, "expected the selected investment to have a headline value"
    assert_select "#investment-gains p.privacy-sensitive", text: widget.headline.format.to_s
  end

  test "a saved security outside the investment options falls back to the default chart" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:msft).id ] })

    get root_path

    assert_response :success
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.all_investments"))}/
  end

  test "the widget keeps its own period apart from the dashboard's" do
    @user.update!(default_period: "last_30_days")

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "last_7_days" } }
    assert_response :see_other
    assert_equal "last_7_days", @user.reload.dashboard_investment_gains_period
    assert_equal "last_30_days", @user.default_period

    get root_path
    assert_equal 7.days.ago.to_date.iso8601, first_charted_date
    assert_select "#investment-gains button[aria-haspopup='menu']", text: Period.last_7_days.label_short
    assert_select "#investment-gains [role='menuitemradio'][aria-checked='true']", text: Period.last_7_days.label_short
  end

  test "a blank period follows the dashboard again and an unknown one is ignored" do
    @user.update!(default_period: "last_30_days")
    @user.update_dashboard_preferences({ "investment_gains_period" => "last_7_days" })

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "nonsense" } }
    assert_equal "last_7_days", @user.reload.dashboard_investment_gains_period

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "" } }
    assert_nil @user.reload.dashboard_investment_gains_period

    get root_path
    assert_equal 30.days.ago.to_date.iso8601, first_charted_date
  end

  test "picking a period keeps the saved investments" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:aapl).id ] })

    patch dashboard_preferences_path, params: { preferences: { investment_gains_period: "last_90_days" } }

    assert_equal [ securities(:aapl).id ], @user.reload.dashboard_investment_gains_security_ids
  end

  test "a member sees only the investments of the accounts shared with them" do
    member = users(:family_member)
    shared, closed, hidden, left_out = accounts(:investment), *%w[CLOSED HIDDEN LEFT-OUT].map { |name| Security.create!(ticker: "GAINS-#{name}", name: "Gains #{name}") }
    shared.share_with!(member, include_in_finances: true)
    hold(shared, closed, date: 1.day.ago.to_date)

    private_account, unfinanced = Array.new(2) do |index|
      @user.family.accounts.create!(name: "Member test #{index}", owner: @user, balance: 0, currency: "USD", accountable: Investment.new)
    end
    unfinanced.share_with!(member, permission: "read_only", include_in_finances: false)
    hold(private_account, hidden)
    hold(private_account, securities(:aapl), amount: 5000, cost_basis: 1, cost_basis_source: "manual")
    hold(unfinanced, left_out)
    assert_not private_account.shared_with?(member)

    sign_in member
    patch dashboard_preferences_path, params: { preferences: { investment_gains_security_ids: [ "", closed.id, hidden.id, left_out.id ] } }
    assert_equal [ closed.id ], member.reload.dashboard_investment_gains_security_ids

    # Saved while the account was shared, say.
    member.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:aapl).id, hidden.id, left_out.id ] })
    get root_path

    assert_response :success
    option = "#investment-gains input[type='checkbox']"
    assert_select "#{option}[value='#{securities(:aapl).id}'][checked]"
    assert_select "#{option}[value='#{closed.id}']"
    assert_select "#{option}[value='#{hidden.id}']", count: 0
    assert_select "#{option}[value='#{left_out.id}']", count: 0

    period = Period.last_30_days
    of_shared = InvestmentStatement::GainsSeries.new(family: @user.family, account_ids: [ shared.id ], period: period)
    # Built for the admin first, on a real store: a member must not read their entry.
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    for_admin, for_member = [ @user, member ].map { |user| @user.family.investment_statement(user: user).gains_widget(period: period, security_ids: []) }
    assert_equal of_shared.widget([]).chart_data, for_member.chart_data
    assert_not_equal for_admin.chart_data, for_member.chart_data
    assert_select "#investment-gains p.privacy-sensitive", text: of_shared.widget([ securities(:aapl).id ]).headline.format.to_s
  end

  private
    def hold(account, security, date: Date.current, amount: 10, **attributes)
      account.holdings.create!(security: security, date: date, qty: 1, price: amount, amount: amount, currency: "USD", **attributes)
    end

    def first_charted_date
      chart = css_select("#investment-gains [data-controller='multi-series-chart']").first
      JSON.parse(chart["data-multi-series-chart-data-value"]).dig("series", 0, "values", 0, "date")
    end
end
