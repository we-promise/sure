require "test_helper"

class Zakat::PaymentsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    ensure_tailwind_build
  end

  test "requires sign in" do
    get zakat_payments_url
    assert_redirected_to new_session_url
  end

  test "records a payment for the signed-in user only" do
    sign_in @admin

    assert_difference -> { @admin.zakat_payments.count }, 1 do
      post zakat_payments_url, params: { zakat_payment: { amount: 250, paid_on: Date.current, kind: "payment", note: "Ramadan" } }
    end

    payment = @admin.zakat_payments.last
    assert_equal @admin.family.currency, payment.currency
    assert_redirected_to zakat_payments_url
  end

  test "ignores a user_id in the params" do
    sign_in @admin

    post zakat_payments_url, params: { zakat_payment: { amount: 10, paid_on: Date.current, user_id: @member.id } }

    assert_equal 0, @member.zakat_payments.count
    assert_equal 1, @admin.zakat_payments.count
  end

  test "rejects a zero amount" do
    sign_in @admin

    assert_no_difference -> { Zakat::Payment.count } do
      post zakat_payments_url, params: { zakat_payment: { amount: 0, paid_on: Date.current } }
    end
    assert_redirected_to zakat_payments_url
    assert flash[:alert].present?
  end

  test "lists only the user's own payments" do
    @admin.zakat_payments.create!(amount: 111, currency: "USD", paid_on: Date.current, note: "mine")
    @member.zakat_payments.create!(amount: 222, currency: "USD", paid_on: Date.current, note: "theirs")
    sign_in @admin

    get zakat_payments_url

    assert_response :success
    assert_includes response.body, "mine"
    assert_not_includes response.body, "theirs"
  end

  test "cannot delete another user's payment" do
    theirs = @member.zakat_payments.create!(amount: 222, currency: "USD", paid_on: Date.current)
    sign_in @admin

    delete zakat_payment_url(theirs)

    assert_response :not_found
    assert Zakat::Payment.exists?(theirs.id)
  end
end
