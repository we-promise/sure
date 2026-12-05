require "test_helper"

class ZakatReviewsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.to_h.merge("preview_features_enabled" => true))
    sign_in @user
    @account = accounts(:depository)
    @date = Date.new(2024, 6, 1)
    @balance = @account.balances.create!(date: @date, currency: "USD", balance: 9000, start_cash_balance: 9000)
    @params = { assessment_date: @date.iso8601, review: { gold_price: "100", quote_source: "Dated dealer receipt", confirmed: "1" },
      accounts: { @account.id => { kind: "cash", share: "100" } } }
  end

  test "saves a dated review, then reports a correction without changing the saved total" do
    get new_zakat_review_path
    assert_response :success
    assert_select "select[name=?]", "accounts[#{@account.id}][kind]"
    assert_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    review = ZakatReview.find_by!(user: @user)
    assert_equal 225, review.snapshot.fetch("total").to_d
    @balance.update!(start_cash_balance: 8300, balance: 8300)
    get zakat_review_path(review)
    assert_response :success
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
    assert_select "meta[name=turbo-cache-control][content=no-cache]"
    assert_select "h2", text: I18n.t("zakat.provisional")
    assert_equal 225, review.reload.snapshot.fetch("total").to_d
  end

  test "pools the dated brokerage cash with bank cash and ignores securities values" do
    brokerage = accounts(:investment)
    @balance.update!(start_cash_balance: 8000, balance: 8000)
    brokerage_balance = brokerage.balances.create!(date: @date, currency: "USD", balance: 11000,
      start_cash_balance: 1000, start_non_cash_balance: 10000)
    @params[:accounts][brokerage.id] = { kind: "cash", share: "100", recent: "0", cash_available: "1" }

    get new_zakat_review_path, params: { locale: :ar }
    assert_response :success
    assert_select "select[name=?]", "accounts[#{brokerage.id}][kind]" do
      assert_select "option[value=cash]", text: I18n.t("zakat.brokerage_cash", locale: :ar)
    end

    assert_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    review = ZakatReview.find_by!(user: @user)
    assert_equal 225, review.snapshot.fetch("total").to_d
    assert_equal 1000, review.snapshot.fetch("balances").fetch(brokerage.id).to_d

    brokerage_balance.update!(start_non_cash_balance: 12000, balance: 13000)
    get zakat_review_path(review)
    assert_response :success
    assert_select "h2", text: I18n.t("zakat.provisional"), count: 0

    brokerage_balance.update!(start_cash_balance: 400, balance: 12400)
    get zakat_review_path(review)
    assert_response :success
    assert_select "h2", text: I18n.t("zakat.provisional")
    assert_equal 225, review.reload.snapshot.fetch("total").to_d

    get new_zakat_review_path, params: { from: review.id }
    assert_response :success
    assert_select "input[type=checkbox][name=?][checked]", "accounts[#{brokerage.id}][cash_available]", count: 0
  end

  test "requires confirmation of brokerage cash availability and the amount without a hawl" do
    brokerage = accounts(:investment)
    brokerage.balances.create!(date: @date, currency: "USD", balance: 1000, start_cash_balance: 1000)
    @params[:accounts][brokerage.id] = { kind: "cash", share: "100" }

    assert_no_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("zakat.issues.brokerage_availability", account: brokerage.name)
    assert_includes response.body, I18n.t("zakat.issues.brokerage_hawl", account: brokerage.name)

    @params[:accounts][brokerage.id].merge!(cash_available: "1", recent: "1000")
    assert_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    assert_equal 225, ZakatReview.find_by!(user: @user).snapshot.fetch("total").to_d
  end

  test "incomplete hawl and missing balance never save a zero estimate" do
    @params[:review][:confirmed] = "0"
    assert_no_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    assert_response :unprocessable_entity
    @params[:review][:confirmed] = "1"
    @balance.destroy!
    assert_no_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    assert_response :unprocessable_entity
  end

  test "loads localized live prices and saves the signed prices shown in the form" do
    @user.family.update!(currency: "USD")
    @balance.update!(date: Date.current, start_cash_balance: 8000, balance: 8000)
    brokerage = accounts(:investment)
    brokerage.balances.create!(date: Date.current, currency: "USD", balance: 11000,
      start_cash_balance: 1000, start_non_cash_balance: 10000)
    @params[:accounts][brokerage.id] = { kind: "cash", share: "100", recent: "0", cash_available: "1" }
    @params[:assessment_date] = Date.current.iso8601
    stub_request(:get, ZakatReview::MetalQuote::FEED_URL).to_return(body: {
      unit: "USD per troy ounce", updated: Time.current.iso8601,
      metals: [ { symbol: "XAU", bid: 3110.34768 }, { symbol: "XAG", bid: 31.1034768 } ]
    }.to_json)

    get new_zakat_review_path(locale: :ar)
    assert_response :success
    assert_select "turbo-frame[src=?]", metal_quotes_zakat_reviews_path(locale: :ar)
    get metal_quotes_zakat_reviews_path(locale: :ar)
    assert_response :success
    assert_select "h2", text: "سعر الصرف:"
    assert_select "a[href=?]", ZakatReview::MetalQuote::SOURCE_URL, text: "Data by Standard Bullion"
    token = css_select("input[name='review[metal_quote]']").first["value"]

    @params[:review] = { confirmed: "1", silver_grams: "600", metal_quote: token }
    assert_difference("ZakatReview.count", 1) { post zakat_reviews_path, params: @params }
    review = ZakatReview.find_by!(user: @user)
    assert_equal 240, review.snapshot.fetch("total").to_d
    assert_equal [ "gold", "silver" ], review.answers.dig("metal_quote", "metals")
    assert_equal "100.0", review.answers["gold_price"]
    assert_equal "1.0", review.answers["silver_price"]
    get zakat_review_path(review)
    assert_select "h2", text: I18n.t("zakat.prices.title")
    assert_requested :get, ZakatReview::MetalQuote::FEED_URL, times: 1
  end

  test "offers a manual quote when the feed fails and does not save without a required price" do
    stub_request(:get, ZakatReview::MetalQuote::FEED_URL).to_timeout
    get metal_quotes_zakat_reviews_path
    assert_response :success
    assert_includes response.body, I18n.t("zakat.prices.unavailable")
    assert_select "input[name='review[metal_quote]']", count: 0

    @params[:review] = { confirmed: "1", metal_quote: "invalid" }
    assert_no_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    assert_response :unprocessable_entity
    assert_includes response.body, I18n.t("zakat.issues.gold_quote")
  end

  test "refuses access to a stored review after its account is no longer visible" do
    post zakat_reviews_path, params: @params
    review = ZakatReview.find_by!(user: @user)
    User.any_instance.stubs(:accessible_accounts).returns(Account.none)
    get zakat_review_path(review)
    assert_response :not_found
    get new_zakat_review_path(from: review.id)
    assert_response :not_found
  end
end
