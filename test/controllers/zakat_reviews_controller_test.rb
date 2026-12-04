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

  test "incomplete hawl and missing balance never save a zero estimate" do
    @params[:review][:confirmed] = "0"
    assert_no_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    assert_response :unprocessable_entity
    @params[:review][:confirmed] = "1"
    @balance.destroy!
    assert_no_difference("ZakatReview.count") { post zakat_reviews_path, params: @params }
    assert_response :unprocessable_entity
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
