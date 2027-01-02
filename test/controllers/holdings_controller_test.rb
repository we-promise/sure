require "test_helper"

class HoldingsControllerTest < ActionDispatch::IntegrationTest
  include SqlQueryCapture
  include EntriesTestHelper

  setup do
    sign_in users(:family_admin)
    @account = accounts(:investment)
    @holding = @account.holdings.first
  end

  test "gets holdings" do
    get holdings_url(account_id: @account.id)
    assert_response :success
  end

  # Each row shows its average cost, so the list loads them all together
  # rather than running the per-holding fallback once per row.
  test "the holdings list reads every row's average cost together" do
    trade_queries = [ 2, 4 ].map do |count|
      account = @account.family.accounts.create!(name: "Batch #{count}", balance: 0, cash_balance: 0, currency: "USD",
                                                 accountable: Investment.new, cost_basis_method: "fifo")
      count.times do |i|
        security = Security.create!(ticker: "HB#{count}#{i}", name: "HB#{count}#{i}")
        entry = account.entries.create!(name: "Buy", date: 2.days.ago.to_date, amount: 100, currency: "USD",
                                        entryable: Trade.new(security: security, qty: 10, price: 10, currency: "USD"))
        HoldingLot.create!(account: account, security: security, source_entry: entry, qty: 10, unit_cost: 10,
                           currency: "USD", acquired_on: entry.date)
        account.holdings.create!(security: security, date: Date.current, qty: 10, price: 12, amount: 120, currency: "USD")
      end

      queries = capture_sql_queries { get holdings_url(account_id: account.id) }
      assert_response :success
      queries.count { |sql| sql.include?('FROM "trades"') || sql.include?('FROM "holding_lots"') }
    end

    assert_equal trade_queries.first, trade_queries.last
  end

  test "gets holding" do
    get holding_path(@holding)

    assert_response :success
  end

  test "shows exact share count without rounding" do
    @holding.update!(qty: 10.374)

    get holding_path(@holding)

    assert_select "##{dom_id(@holding, :shares)}", text: "10.374"
  end

  # The quote is in the listing's currency; the value and cost beside it are in
  # the holding's. Showing the quote alone put a foreign figure among them.
  test "shows a quote in another currency converted to the holding's, with the quote beside it" do
    Security.any_instance.stubs(:current_price).returns(Money.new(200, "EUR"))
    ExchangeRate.create!(from_currency: "EUR", to_currency: @holding.currency, date: Date.current, rate: 1.1)

    get holding_path(@holding)

    price = css_select("##{dom_id(@holding, :current_market_price)}").text.squish
    assert_includes price, Money.new(220, @holding.currency).format
    assert_includes price, "(#{Money.new(200, "EUR").format})"
  end

  test "shows the exact stored quantity for a small crypto holding in the holdings list" do
    account = accounts(:crypto)
    security = Security.create!(
      ticker: "CRYPTO:BTC",
      name: "Bitcoin",
      exchange_operating_mic: "XCBS",
      offline: true
    )
    holding = account.holdings.create!(
      security: security,
      date: Date.current,
      qty: BigDecimal("0.000000000000000148"),
      price: 100_000,
      amount: 14.884,
      currency: "USD"
    )

    get holdings_url(account_id: account.id)

    assert_select "##{dom_id(holding)} p", text: "0.000000000000000148 shares"
  end

  test "destroys holding and associated entries" do
    assert_difference -> { Holding.count } => -1,
                      -> { Entry.count } => -1 do
      delete holding_path(@holding)
    end

    assert_redirected_to account_path(@holding.account)
    assert_empty @holding.account.entries.where(entryable: @holding.account.trades.where(security: @holding.security))
  end

  test "updates cost basis with total amount divided by qty" do
    # Given: holding with 10 shares
    @holding.update!(qty: 10, cost_basis: nil, cost_basis_source: nil, cost_basis_locked: false)

    # When: user submits total cost basis of $100 (should become $10 per share)
    patch holding_path(@holding), params: { holding: { cost_basis: "100.00" } }

    # Redirects to account page holdings tab to refresh list
    assert_redirected_to account_path(@holding.account, tab: "holdings")
    @holding.reload

    # Then: cost_basis should be per-share ($10), not total
    assert_equal 10.0, @holding.cost_basis.to_f
    assert_equal "manual", @holding.cost_basis_source
    assert @holding.cost_basis_locked?
  end

  test "updates cost basis with the submitted per-share cost" do
    @holding.update!(qty: 10, cost_basis: nil, cost_basis_source: nil, cost_basis_locked: false)

    # 10 x 0.0049 is 0.049, which a total rounded to cents would turn into 0.005
    patch holding_path(@holding), params: { holding: { per_share_cost_basis: "0.0049" } }

    @holding.reload
    assert_equal BigDecimal("0.0049"), @holding.cost_basis
    assert_equal "manual", @holding.cost_basis_source
    assert @holding.cost_basis_locked?
  end

  test "an empty cost basis is not saved as zero" do
    @holding.update!(qty: 10, cost_basis: nil, cost_basis_source: nil, cost_basis_locked: false)

    patch holding_path(@holding), params: { holding: { per_share_cost_basis: "" } }

    @holding.reload
    assert_nil @holding.cost_basis
    assert_not @holding.cost_basis_locked?
    assert_equal I18n.t("holdings.update.error"), flash[:alert]
  end

  test "cost basis editor shows the stored decimals of a per-share cost below a cent" do
    @holding.update!(qty: 10, cost_basis: 0.0049, cost_basis_locked: true)

    get holding_path(@holding)

    form_id = "#{dom_id(@holding, :drawer_cost_basis)}_holding"
    assert_select "##{form_id}_per_share_cost_basis[value='0.0049']"
    assert_select "##{form_id}_total_cost_basis[value='0.05']"
  end

  test "cost basis editor reads per share times quantity equals total" do
    @holding.update!(qty: 10, cost_basis: 12.5)

    get holding_path(@holding)

    form_id = "#{dom_id(@holding, :drawer_cost_basis)}_holding"
    assert_select "form[data-controller=cost-basis-form]" do |forms|
      rows = forms.first.element_children.select { |node| node.matches?(".form-field, p") }
      assert_equal 3, rows.size
      assert rows[0].at_css("input##{form_id}_per_share_cost_basis[name='holding[per_share_cost_basis]'][value='12.50']")
      assert_equal "× 10 shares", rows[1].text.squish
      assert rows[2].at_css("input##{form_id}_total_cost_basis:not([name])[value='125.00']")
    end
    assert_select "label[for=#{form_id}_per_share_cost_basis]", text: /\A\s*#{I18n.t("holdings.cost_basis_cell.per_share_label")}\s*\*\s*\z/
    assert_select "input##{form_id}_per_share_cost_basis[required]"
    assert_select "label[for=#{form_id}_total_cost_basis]", text: "= #{I18n.t("holdings.cost_basis_cell.total_cost_basis_label")}"
    assert_select "[data-cost-basis-form-target=perShareValue]", count: 0
  end

  test "cost basis editor keeps two decimals for zero-decimal currencies" do
    @holding.update!(qty: 2, cost_basis: 12.2, currency: "JPY")

    get holding_path(@holding)

    form_id = "#{dom_id(@holding, :drawer_cost_basis)}_holding"
    assert_select "##{form_id}_total_cost_basis[value='24.40']"
    assert_select "##{form_id}_per_share_cost_basis[value='12.20']"
  end

  # money_field#pasteAmount leaves pastes unrounded on step="any" fields.
  test "cost basis editor does not round pasted values to its display decimals" do
    get holding_path(@holding)

    assert_select "form[data-controller=cost-basis-form] [data-controller=money-field]", count: 2
    assert_select "form[data-controller=cost-basis-form] input[step=any]", count: 2
  end

  test "cost basis editor blurs its values in privacy mode" do
    get holding_path(@holding)

    assert_select "form[data-controller=cost-basis-form]" do
      assert_select "input.privacy-sensitive.privacy-sensitive-interactive", count: 2
      assert_select "span.privacy-sensitive", text: /shares\z/, count: 1
    end
  end

  test "cost basis editor submits through Turbo so the overwrite confirmation shows" do
    @holding.update!(qty: 10, cost_basis: 12.5, cost_basis_locked: true)

    get holding_path(@holding)

    assert_select "form[data-controller=cost-basis-form][data-turbo-frame=_top][data-turbo-confirm]"
    assert_select "form[data-controller=cost-basis-form][data-turbo=false]", count: 0
  end

  test "cost basis overwrite confirmation labels its button in the user's language" do
    users(:family_admin).update!(locale: "de")
    @holding.update!(qty: 10, cost_basis: 12.5, cost_basis_locked: true)

    get holding_path(@holding)

    form = css_select("form[data-controller=cost-basis-form]").first
    confirmation = JSON.parse(form["data-turbo-confirm"])
    assert_equal I18n.t("holdings.cost_basis_cell.overwrite_confirm_title", locale: :de), confirmation["title"]
    assert_equal I18n.t("shared.custom_confirm.default_btn_text", locale: :de), confirmation["confirmText"]
  end

  test "cost basis editor shows a stored zero basis instead of placeholders" do
    @holding.update!(qty: 10, cost_basis: 0, cost_basis_locked: true)

    get holding_path(@holding)

    form_id = "#{dom_id(@holding, :drawer_cost_basis)}_holding"
    assert_select "##{form_id}_per_share_cost_basis[value='0.00']"
    assert_select "##{form_id}_total_cost_basis[value='0.00']"
  end

  test "cost basis editor leaves the fields empty for an unknown zero basis" do
    # Providers report 0 when they don't know the basis; avg_cost then falls
    # back to the trades, so the editor must not offer 0 for saving.
    @holding.update!(qty: 10, cost_basis: 0, cost_basis_locked: false)

    get holding_path(@holding)

    form_id = "#{dom_id(@holding, :drawer_cost_basis)}_holding"
    assert_select "##{form_id}_per_share_cost_basis:not([value])"
    assert_select "##{form_id}_total_cost_basis:not([value])"
  end

  test "cost basis editor keeps the equation operators readable" do
    get holding_path(@holding)

    # Decorative icons (an svg in a labelled button) may be hidden; text may not.
    assert_select "form[data-controller=cost-basis-form] [aria-hidden]:not(svg)", count: 0
  end

  test "cost basis editor in the holdings list uses its own field ids" do
    holding = @account.current_holdings.first
    holding.update!(cost_basis_locked: false)

    get holdings_url(account_id: @account.id)

    assert_select "##{dom_id(holding, :popover_cost_basis)}_holding_per_share_cost_basis[name='holding[per_share_cost_basis]']", count: 1
    assert_select "[id^=drawer_cost_basis_]", count: 0
  end

  test "unlock_cost_basis removes lock" do
    # Given: locked holding
    @holding.update!(cost_basis: 50.0, cost_basis_source: "manual", cost_basis_locked: true)

    # When: user unlocks
    post unlock_cost_basis_holding_path(@holding)

    # Redirects to account page holdings tab to refresh list
    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.unlock_cost_basis.success"), flash[:notice]
    @holding.reload

    # Then: lock is removed but cost_basis and source remain
    assert_not @holding.cost_basis_locked?
    assert_equal 50.0, @holding.cost_basis.to_f
    assert_equal "manual", @holding.cost_basis_source
  end

  # Unlocking the latest row also releases the position's earlier locks, so the
  # confirmation must say so before the user loses a figure set on another date.
  test "unlock confirmation says earlier locks on the position are released too" do
    @holding.update!(cost_basis: 50.0, cost_basis_source: "manual", cost_basis_locked: true)

    { en: /earlier date/, nl: /eerdere datum/ }.each do |locale, earlier_locks|
      users(:family_admin).update!(locale: locale.to_s)

      get holding_path(@holding)

      button = css_select("form[action='#{unlock_cost_basis_holding_path(@holding)}'] [data-turbo-confirm]").first
      assert button, "the unlock button carries a confirmation"
      assert_match earlier_locks, JSON.parse(button["data-turbo-confirm"])["body"]
    end
  end

  test "reset_security restores the provider security and confirms it" do
    @holding.account.update!(plaid_account: plaid_accounts(:one))
    @holding.update!(security: securities(:msft), provider_security: securities(:aapl), security_locked: true)

    post reset_security_holding_path(@holding)

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.reset_security.success"), flash[:notice]
    assert_equal securities(:aapl), @holding.reload.security
  end

  # A remap onto a position with its own opening lot merges the two. The
  # reset restates both securities, as a remap restates its target, so the
  # lots match the holdings straight away rather than at the next sync.
  test "reset_security restates both securities' lots" do
    account = users(:family_admin).family.accounts.create!(name: "Reset lots", balance: 1000, cash_balance: 1000, currency: "USD", accountable: Investment.new)
    item = users(:family_admin).family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
    original = Security.create!(ticker: "RSTA", name: "RSTA")
    replacement = Security.create!(ticker: "RSTB", name: "RSTB")
    [ original, replacement ].each do |security|
      Security::Price.insert_all((5.days.ago.to_date..Date.current).map { |date| { security_id: security.id, date: date, price: 30, currency: "USD" } })
    end
    create_trade(original, account: account, qty: 10, price: 40, date: 3.days.ago.to_date)
    provider_row = account.holdings.create!(security: original, date: Date.current, qty: 15, price: 30, amount: 450, currency: "USD", account_provider: provider)
    account.holdings.create!(security: replacement, date: Date.current, qty: 6, price: 30, amount: 180, currency: "USD", account_provider: provider)
    Holding::Materializer.new(account, strategy: :reverse).materialize_holdings
    assert_equal [ 5, 6 ], [ original, replacement ].map { |security| HoldingLot.opening.find_by!(security: security).qty }

    provider_row.remap_security!(replacement)
    Holding::Materializer.new(account.reload, strategy: :reverse).materialize_holdings
    merged = account.holdings.find_by!(security: replacement, date: Date.current)

    post reset_security_holding_path(merged)

    assert_redirected_to account_path(account, tab: "holdings")
    assert_not HoldingLot.exists?(security: replacement), "the replacement holds nothing once its row is reset"
    assert_equal [ [ account.id, original.id ] ].to_set, HoldingLot.in_partition([ account.id ], [ original.id ]),
      "the original's lots add up to its position again"
  end

  # The reset and its restatement are one change: a restatement that fails
  # leaves the holding, its trades and its lots where they were, and says so.
  test "a reset whose restatement fails is not applied" do
    @holding.account.update!(plaid_account: plaid_accounts(:one))
    @holding.update!(security: securities(:msft), provider_security: securities(:aapl), security_locked: true)
    create_trade(securities(:msft), account: @account, qty: 3, price: 10, date: Date.current)
    HoldingLot.create!(account: @account, security: securities(:msft), origin_security: securities(:aapl), qty: 3, currency: "USD")
    Balance::Materializer.any_instance.stubs(:materialize_balances).raises(RuntimeError, "restatement failed")

    assert_error_reported(RuntimeError) { post reset_security_holding_path(@holding) }

    assert_equal I18n.t("holdings.reset_security.failed"), flash[:alert]
    @holding.reload
    assert_equal [ securities(:msft), securities(:aapl) ], [ @holding.security, @holding.provider_security ]
    assert_equal 1, @account.trades.where(security: securities(:msft)).count, "the trade stays on the remapped security"
    assert_equal 1, @account.holding_lots.where(security: securities(:msft)).count, "the lot stays on the remapped security"
  end

  # Remapping brings the chosen security online, but the combobox carries no
  # country, so a row the resolver saved with the family's hint keeps it.
  test "remapping onto a hint-country security leaves its region unset" do
    Security.expects(:search_provider).returns([])
    hinted = Security::Resolver.new("REG-REMAP", exchange_operating_mic: "XNAS", country_code: "GB").resolve
    assert hinted.offline?, "precondition: the resolver created the row offline"

    patch remap_security_holding_path(@holding), params: { security_id: "REG-REMAP|XNAS" }

    hinted.reload
    assert_equal hinted, @holding.reload.security
    refute hinted.offline?
    assert_nil hinted.region, "the family's hint country became the security's region"
    assert_nil hinted.development_status
  end

  # Both take the account row lock before any write, as a sync and a lot edit
  # do, so they serialise with them in one lock order.
  test "a reset locks the account before changing anything" do
    linked_remapped_holding
    expect_locked_change(:reset_security_to_provider!)

    post reset_security_holding_path(@holding)

    assert_redirected_to account_path(@holding.account, tab: "holdings")
  end

  test "a remap locks the account before changing anything" do
    linked_remapped_holding
    expect_locked_change(:remap_security!, saving: Security)

    patch remap_security_holding_path(@holding), params: { security_id: "NVDA|XNAS" }

    assert_redirected_to account_path(@holding.account, tab: "holdings")
  end

  test "remap_security brings offline security back online" do
    # Given: the target security is marked offline (e.g. created by a failed QIF import)
    msft = securities(:msft)
    msft.update!(offline: true, failed_fetch_count: 3)

    # When: user explicitly selects it from the provider search and saves
    patch remap_security_holding_path(@holding), params: { security_id: "MSFT|XNAS" }

    # Then: the security is brought back online and the holding is remapped
    assert_redirected_to account_path(@holding.account, tab: "holdings")
    @holding.reload
    msft.reload
    assert_equal msft.id, @holding.security_id
    assert_not msft.offline?
    assert_equal 0, msft.failed_fetch_count
  end

  test "sync_prices redirects with alert for offline security" do
    @holding.security.update!(offline: true)

    post sync_prices_holding_path(@holding)

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.sync_prices.unavailable"), flash[:alert]
  end

  test "sync_prices syncs market data and redirects with notice" do
    Security.any_instance.expects(:import_provider_prices).with(
      start_date: 31.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).returns([ 31, nil ])
    Security.any_instance.stubs(:import_provider_details)
    materializer = mock("materializer")
    materializer.expects(:materialize_balances).once
    Balance::Materializer.expects(:new).with(
      @holding.account,
      strategy: :forward,
      security_ids: [ @holding.security_id ]
    ).returns(materializer)

    post sync_prices_holding_path(@holding)

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.sync_prices.success"), flash[:notice]
  end

  # A caller of import_provider_details that must not ask for a
  # classification: a manual price refresh is not a classification sync.
  test "sync_prices does not ask for a classification" do
    Security.any_instance.stubs(:import_provider_prices).returns([ 31, nil ])
    Security.any_instance.expects(:import_provider_details).with(Not(has_entry(include_classification: true))).once
    Balance::Materializer.stubs(:new).returns(stub(materialize_balances: true))

    post sync_prices_holding_path(@holding)
  end

  test "sync_prices shows provider error inline when provider returns no prices" do
    Security.any_instance.stubs(:import_provider_prices).returns([ 0, "Yahoo Finance rate limit exceeded" ])
    Security.any_instance.stubs(:import_provider_details)

    post sync_prices_holding_path(@holding)

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal "Yahoo Finance rate limit exceeded", flash[:alert]
  end

  test "remap_security on a negative-amount holding redirects with success notice" do
    # The materializer writes such rows with upsert_all, skipping validations.
    @holding.update_columns(qty: -22, amount: BigDecimal("-3187.80"))
    msft = securities(:msft)
    Balance::Materializer.any_instance.stubs(:materialize_balances)

    patch remap_security_holding_path(@holding), params: { security_id: "MSFT|XNAS" }

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.remap_security.success"), flash[:notice]
    assert_nil flash[:alert]
    @holding.reload
    assert_equal msft.id, @holding.security_id
    assert @holding.security_locked?
  end

  test "remap_security rolls the remap back when re-materialising fails" do
    old_security_id = @holding.security_id
    create_trade(@holding.security, account: @account, qty: 3, price: 10, date: Date.current)
    trades_before = @account.trades.where(security_id: old_security_id).count
    Balance::Materializer.any_instance.stubs(:materialize_balances).raises(StandardError, "forced test failure")

    assert_error_reported(StandardError) do
      assert_no_difference -> { Security.count } do
        patch remap_security_holding_path(@holding), params: { security_id: "NEWREMAP|XNAS" }
      end
    end

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.remap_security.failed"), flash[:alert]
    assert_nil flash[:notice]
    assert_equal old_security_id, @holding.reload.security_id
    assert_not @holding.security_locked?
    assert_equal trades_before, @account.trades.where(security_id: old_security_id).count
  end

  test "remap_security with a security that cannot be saved shows an alert" do
    # An unknown price provider fails the Security inclusion validation.
    old_security_id = @holding.security_id

    assert_no_difference -> { Security.count } do
      patch remap_security_holding_path(@holding), params: { security_id: "NEWREMAP|XNAS|not_a_provider" }
    end

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.remap_security.failed"), flash[:alert]
    assert_equal old_security_id, @holding.reload.security_id
  end

  # The drawer's remap form submits as a turbo-stream inside the drawer's
  # turbo-frame, where a plain redirect lands as "Content missing".
  test "remap_security failure answers a turbo-stream request with a redirect action" do
    Balance::Materializer.any_instance.stubs(:materialize_balances).raises(StandardError, "forced test failure")

    assert_error_reported(StandardError) do
      patch remap_security_holding_path(@holding), params: { security_id: "MSFT|XNAS" }, as: :turbo_stream
    end

    assert_turbo_stream_redirect_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.remap_security.failed"), flash[:alert]
  end

  test "remap_security without a ticker answers a turbo-stream request with a redirect action" do
    patch remap_security_holding_path(@holding), params: { security_id: "" }, as: :turbo_stream

    assert_turbo_stream_redirect_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.remap_security.security_not_found"), flash[:alert]
  end

  test "reset_security rolls the reset back when a holding write fails" do
    original = @holding.security
    remapped = securities(:msft)
    create_trade(original, account: @account, qty: 3, price: 10, date: Date.current)
    @holding.remap_security!(remapped)
    trades_on_remapped = @account.trades.where(security: remapped).count
    assert_operator trades_on_remapped, :>, 0

    # Fail the last step, the lot move, after the holdings and the trades have
    # already been written back, so the rollback has real writes to undo.
    HoldingLot.stubs(:move!).raises(ActiveRecord::StatementInvalid, "forced test failure")

    assert_error_reported(ActiveRecord::StatementInvalid) do
      post reset_security_holding_path(@holding)
    end

    assert_redirected_to account_path(@holding.account, tab: "holdings")
    assert_equal I18n.t("holdings.reset_security.failed"), flash[:alert]
    assert_nil flash[:notice]
    assert_equal remapped.id, @holding.reload.security_id
    assert_equal trades_on_remapped, @account.trades.where(security: remapped).count
  end

  # The holding's account is linked but its provider sends no holdings, so its
  # positions come from trades (#4302). Refreshing one security's prices must
  # keep them.
  test "sync_prices keeps trade-derived positions on a linked account without a provider snapshot" do
    account, security = linked_account_with_trade(users(:family_admin).family)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    holding = account.current_holdings.find_by!(security: security)
    Security.any_instance.stubs(:import_provider_prices).returns([ 1, nil ])
    Security.any_instance.stubs(:import_provider_details)

    post sync_prices_holding_path(holding)

    assert_redirected_to account_path(account, tab: "holdings")
    assert_equal 2, account.reload.current_holdings.find_by!(security: security).qty
    assert_equal 10_000 - 2 * 200, account.cash_balance
  end

  test "remap_security keeps trade-derived positions on a linked account without a provider snapshot" do
    account, security = linked_account_with_trade(users(:family_admin).family)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    holding = account.current_holdings.find_by!(security: security)
    remapped = Security.create!(ticker: "RMPX", name: "Remapped", exchange_operating_mic: "XNAS")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: remapped, date: date, price: 200) }

    patch remap_security_holding_path(holding), params: { security_id: "RMPX|XNAS" }

    assert_redirected_to account_path(account, tab: "holdings")
    assert_equal 2, account.reload.current_holdings.find_by!(security: remapped).qty
    assert_equal 10_000 - 2 * 200, account.cash_balance
  end

  test "manual prices are offered for an offline security with a trade in a self-hosted instance" do
    security = offline_security_held_by(accounts(:investment))
    holding = Holding.find_by!(security: security)

    with_self_hosting do
      get manual_prices_holding_path(holding)
    end

    assert_response :success
    assert_select "textarea[name='prices_text']"
  end

  test "manual prices are not offered for a listed security" do
    security = offline_security_held_by(accounts(:investment))
    security.update!(offline: false)

    with_self_hosting do
      get manual_prices_holding_path(Holding.find_by!(security: security))
    end

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
    assert_equal I18n.t("holdings.manual_prices.unavailable"), flash[:alert]
  end

  test "manual prices are not offered for an offline security with a resolution reason" do
    security = offline_security_held_by(accounts(:investment))
    security.update!(offline_reason: "health_check_failed")

    with_self_hosting do
      get manual_prices_holding_path(Holding.find_by!(security: security))
    end

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
    assert_equal I18n.t("holdings.manual_prices.unavailable"), flash[:alert]
  end

  test "manual prices are not offered for an offline security with a price provider" do
    security = offline_security_held_by(accounts(:investment))
    security.update!(price_provider: "yahoo_finance")

    with_self_hosting do
      get manual_prices_holding_path(Holding.find_by!(security: security))
    end

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
    assert_equal I18n.t("holdings.manual_prices.unavailable"), flash[:alert]
    assert_empty security.prices
  end

  test "manual prices are not offered in managed mode" do
    security = offline_security_held_by(accounts(:investment))

    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    get manual_prices_holding_path(Holding.find_by!(security: security))

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
    assert_equal I18n.t("holdings.manual_prices.unavailable"), flash[:alert]
  end

  test "manual prices are not offered for a holding with no trade behind it" do
    account = accounts(:investment)
    security = Security.create!(ticker: "HELD#{SecureRandom.hex(3).upcase}", offline: true)
    holding = account.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 1, price: 20, amount: 20, currency: account.currency)

    with_self_hosting do
      get manual_prices_holding_path(holding)
    end

    assert_redirected_to account_path(account, tab: "holdings")
    assert_equal I18n.t("holdings.manual_prices.unavailable"), flash[:alert]
  end

  test "managed mode cannot import manual prices by direct POST" do
    security = offline_security_held_by(accounts(:investment))

    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
      prices_text: "#{2.days.ago.to_date.iso8601}, 21.5"
    }

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
    assert_equal I18n.t("holdings.manual_prices.unavailable"), flash[:alert]
    assert_empty security.prices
  end

  test "imports closes and syncs the account" do
    security = offline_security_held_by(accounts(:investment))
    Account.any_instance.expects(:sync_later).once

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        prices_text: "#{2.days.ago.to_date.iso8601}, 21.5\n#{1.day.ago.to_date.iso8601}, 22"
      }
    end

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
    assert_equal I18n.t("holdings.import_manual_prices.success"), flash[:notice]
    assert_equal [ BigDecimal("21.5"), BigDecimal("22") ], security.prices.order(:date).pluck(:price)
  end

  test "a rejected row shows its error and writes nothing" do
    security = offline_security_held_by(accounts(:investment))

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        prices_text: "#{1.day.ago.to_date.iso8601}, 21.5\n#{1.day.from_now.to_date.iso8601}, 22"
      }
    end

    assert_response :unprocessable_entity
    assert_select "li", text: /Date must not be in the future/
    assert_empty security.prices
  end

  test "an incomplete nonblank row is reported instead of silently dropped" do
    security = offline_security_held_by(accounts(:investment))

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        prices_text: "#{2.days.ago.to_date.iso8601}, 21.5\n#{1.day.ago.to_date.iso8601},"
      }
    end

    assert_response :unprocessable_entity
    assert_select "li", text: /Price must be a number/
    assert_empty security.prices
  end

  test "row numbers account for blank lines before a bad row" do
    security = offline_security_held_by(accounts(:investment))

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        prices_text: "\n#{1.day.from_now.to_date.iso8601}, 22"
      }
    end

    assert_response :unprocessable_entity
    assert_select "li", text: /Row 2:/
    assert_empty security.prices
  end

  test "a Turbo form submission renders the HTML form with row errors" do
    security = offline_security_held_by(accounts(:investment))

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)),
           params: { prices_text: "#{1.day.from_now.to_date.iso8601}, 22" },
           as: :turbo_stream
    end

    assert_response :unprocessable_entity
    assert_select "textarea[name='prices_text']"
  end

  test "read-only members cannot see the manual price entry point" do
    security = offline_security_held_by(accounts(:investment))
    member = users(:family_member)
    account = accounts(:investment)
    account.account_shares.create!(user: member, permission: :read_only)

    sign_in member
    with_self_hosting do
      get holding_path(Holding.find_by!(security: security))
    end

    assert_select "##{dom_id(Holding.find_by!(security: security), :manual_prices_section)}", count: 0
  end

  test "a security with two stored currencies offers a currency choice" do
    security = offline_security_held_by(accounts(:investment))
    security.prices.create!(date: 3.days.ago.to_date, price: 20, currency: "USD")
    security.prices.create!(date: 3.days.ago.to_date, price: 18, currency: "EUR")

    with_self_hosting do
      get manual_prices_holding_path(Holding.find_by!(security: security))
    end

    assert_response :success
    assert_select "select[name='currency']"
  end

  test "the form uses the trade currency when the holding currency differs" do
    account = accounts(:investment)
    security = Security.create!(ticker: "FX#{SecureRandom.hex(3).upcase}", offline: true)
    account.entries.create!(
      date: 3.days.ago.to_date, name: "Buy", amount: 200, currency: "EUR",
      entryable: Trade.new(security: security, qty: 10, price: 20, currency: "EUR")
    )
    holding = account.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 10, price: 20,
                                       amount: 200, currency: account.currency)

    with_self_hosting do
      get manual_prices_holding_path(holding)
    end

    assert_response :success
    assert_select "input[name='currency'][value='EUR']", count: 1
  end

  test "currency choices are limited to accounts the importer will accept" do
    family = accounts(:investment).family
    security = Security.create!(ticker: "MYFUND#{SecureRandom.hex(3).upcase}", name: "My Fund", offline: true)

    # A linked account's provider-sourced holding survives a sync without a
    # trade, so it is eligible. With no trades or prices, USD comes from the
    # holdings fallback that this test is meant to exercise.
    linked = family.accounts.create!(
      name: "Linked", balance: 10_000, cash_balance: 10_000, currency: "USD", accountable: Investment.new
    )
    item = family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    linked.account_providers.create!(provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
    linked.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 5, price: 20,
                            amount: 100, currency: "USD")
    linked.auto_share_with_family!

    # A holding with no trade behind it in a second unlinked account: a
    # forward sync would purge it, so the importer rejects its currency.
    other = family.accounts.create!(
      name: "Second #{SecureRandom.hex(3)}", balance: 100, cash_balance: 100, currency: "EUR",
      accountable: Investment.new
    )
    other.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 5, price: 20,
                           amount: 100, currency: "EUR")

    with_self_hosting do
      get manual_prices_holding_path(linked.holdings.find_by!(security: security))
    end

    assert_response :success
    assert_select "input[name='currency'][value='USD']", count: 1
    assert_select "select[name='currency']", count: 0
  end

  test "resyncs every writable account holding the security" do
    security = offline_security_held_by(accounts(:investment))
    second = accounts(:investment).dup
    second.update!(name: "Second #{SecureRandom.hex(3)}")
    second.entries.create!(
      date: 3.days.ago.to_date, name: "Buy", amount: 100, currency: "USD",
      entryable: Trade.new(security: security, qty: 5, price: 20, currency: "USD")
    )
    second.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 5, price: 20,
                            amount: 100, currency: "USD")

    Account.any_instance.expects(:sync_later).twice

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security, account: accounts(:investment))), params: {
        prices_text: "#{2.days.ago.to_date.iso8601}, 21.5"
      }
    end

    assert_response :redirect
  end

  test "a stale currency submission is rejected instead of saving amounts under another currency" do
    security = offline_security_held_by(accounts(:investment))

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        currency: "EUR", prices_text: "#{2.days.ago.to_date.iso8601}, 21.5"
      }
    end

    assert_response :unprocessable_entity
    assert_select "li", text: /Currency is not allowed for this security/
    assert_select "input[name='currency'][value='USD']", count: 1
    assert_select "p", text: /Currency: USD/
    assert_empty security.prices
  end

  test "mixed trade currencies do not offer a currency choice the importer always rejects" do
    account = accounts(:investment)
    security = Security.create!(ticker: "MIX#{SecureRandom.hex(3).upcase}", name: "Mixed", offline: true)
    account.entries.create!(
      date: 3.days.ago.to_date, name: "Buy USD", amount: 200, currency: "USD",
      entryable: Trade.new(security: security, qty: 10, price: 20, currency: "USD")
    )
    account.entries.create!(
      date: 2.days.ago.to_date, name: "Buy EUR", amount: 180, currency: "EUR",
      entryable: Trade.new(security: security, qty: 10, price: 18, currency: "EUR")
    )
    holding = account.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 10, price: 20,
                                       amount: 200, currency: "USD")

    with_self_hosting do
      get manual_prices_holding_path(holding)
      assert_redirected_to account_path(account, tab: "holdings")

      post import_manual_prices_holding_path(holding), params: {
        currency: "USD", prices_text: "#{2.days.ago.to_date.iso8601}, 21.5"
      }
    end

    assert_redirected_to account_path(account, tab: "holdings")
    assert_empty security.prices
  end

  test "import errors are translated for zh-CN and the currency selector has a label" do
    users(:family_admin).update!(locale: "zh-CN")
    security = offline_security_held_by(accounts(:investment))
    security.prices.create!(date: 3.days.ago.to_date, price: 20, currency: "USD")
    security.prices.create!(date: 3.days.ago.to_date, price: 18, currency: "EUR")

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        prices_text: "#{1.day.from_now.to_date.iso8601}, 22"
      }
    end

    assert_response :unprocessable_entity
    assert_select "li", text: /日期不能晚于今天/
    assert_select "label", text: /币种/
  end

  test "a running sync is asked for a full resync after an import" do
    security = offline_security_held_by(accounts(:investment))
    running = accounts(:investment).syncs.create!(status: "syncing")
    Account.any_instance.expects(:sync_later).never

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        prices_text: "#{2.days.ago.to_date.iso8601}, 21.5"
      }
    end

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
    assert running.reload.full_resync_requested
  end

  test "a sync that stopped syncing before it was flagged gets a fresh sync" do
    security = offline_security_held_by(accounts(:investment))
    accounts(:investment).syncs.create!(status: "syncing")
    Sync.any_instance.stubs(:syncing?).returns(false)
    Account.any_instance.expects(:sync_later).once

    with_self_hosting do
      post import_manual_prices_holding_path(Holding.find_by!(security: security)), params: {
        prices_text: "#{2.days.ago.to_date.iso8601}, 21.5"
      }
    end

    assert_redirected_to account_path(accounts(:investment), tab: "holdings")
  end

  private
    def assert_turbo_stream_redirect_to(url)
      assert_response :success
      assert_equal "text/vnd.turbo-stream.html", response.media_type
      assert_includes response.body, %(action="redirect")
      assert_includes response.body, %(target="#{ERB::Util.html_escape(url)}")
    end

    # A linked account whose provider sends no holdings, holding 2 shares
    # bought five days ago at 200.
    def linked_account_with_trade(family)
      account = family.accounts.create!(
        name: "Linked brokerage", balance: 10_000, cash_balance: 10_000, currency: "USD", accountable: Investment.new
      )
      item = family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      account.account_providers.create!(provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
      security = Security.create!(ticker: "TRDX", name: "Traded")
      (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 200) }
      account.entries.create!(
        name: "Buy", date: 5.days.ago.to_date, amount: 400, currency: "USD",
        entryable: Trade.new(qty: 2, price: 200, security: security, currency: "USD", investment_activity_label: "Buy")
      )
      account.entries.create!(
        name: "Balance", date: 1.day.ago.to_date, amount: 10_000, currency: "USD",
        entryable: Valuation.new(kind: "current_anchor")
      )
      account.auto_share_with_family!
      [ account, security ]
    end

    def offline_security_held_by(account)
      security = Security.create!(ticker: "MYFUND#{SecureRandom.hex(3).upcase}", name: "My Fund", offline: true)
      account.entries.create!(
        date: 3.days.ago.to_date, name: "Buy", amount: 200, currency: "USD",
        entryable: Trade.new(security: security, qty: 10, price: 20, currency: "USD")
      )
      account.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 10, price: 20, amount: 200, currency: "USD")
      security
    end

    def linked_remapped_holding
      @holding.account.update!(plaid_account: plaid_accounts(:one))
      @holding.update!(security: securities(:msft), provider_security: securities(:aapl), security_locked: true)
    end

    # Mocha verifies these at teardown, so a request that skips the lock, the
    # change or the restatement fails.
    # `saving` names a model whose save! must come after the lock too.
    def expect_locked_change(change, saving: nil)
      order = sequence(change.to_s)
      Account.any_instance.expects(:lock!).at_least_once.in_sequence(order).returns(true)
      saving.any_instance.expects(:save!).in_sequence(order).returns(true) if saving
      Holding.any_instance.expects(change).in_sequence(order).returns(true)
      Balance::Materializer.any_instance.expects(:materialize_balances).in_sequence(order)
    end
end
