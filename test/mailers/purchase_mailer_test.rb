require "test_helper"

class PurchaseMailerTest < ActionMailer::TestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    @purchase = linked_fixture_purchase
    @purchase.update!(merchant: "Amazon.com", order_number: "112-1234567-1234567", total: BigDecimal("10.00"), currency: "USD")
  end

  test "processed lists the items and the linked transaction" do
    mail = PurchaseMailer.with(purchase: @purchase).processed

    assert_equal [ @user.email ], mail.to
    assert_equal I18n.t("purchase_mailer.processed.subject", merchant: "Amazon.com", total: "$10.00"), mail.subject
    body = mail.text_part.body.decoded
    assert_includes body, "Coffee beans"
    assert_includes body, "Food & Drink"
    assert_includes body, "Starbucks"
    assert_includes body, routes.purchase_url(@purchase, host: "example.com")
  end

  test "a default category is named in the recipient's language" do
    @user.update!(locale: "pl")

    mail = PurchaseMailer.with(purchase: @purchase).processed

    [ mail.text_part, mail.html_part ].each { assert_includes _1.body.decoded, "Jedzenie i napoje" }
  end

  test "a purchase whose shop wasn't read gets a heading without one" do
    @purchase.update!(merchant: nil)

    %i[processed matched unmatched needs_matching].each do |action|
      @purchase.update!(status: action) unless action == :processed
      mail = PurchaseMailer.with(purchase: @purchase).public_send(action)

      body = mail.text_part.body.decoded
      assert_includes body, I18n.t("purchase_mailer.#{action}.heading_unknown_merchant")
      refute_includes body, "from your order"
    end
  end

  test "an unknown currency is shown as read, not a crash" do
    @purchase.update!(currency: "ZL", total: BigDecimal("12.50"))

    mail = PurchaseMailer.with(purchase: @purchase).processed

    assert_includes mail.subject, "12.5 ZL"
  end

  test "processed says it waits for the payment when nothing is linked" do
    purchase = purchases(:allegro_awaiting)

    body = PurchaseMailer.with(purchase:).processed.text_part.body.decoded

    assert_includes body, I18n.t("purchase_mailer.processed.waiting")
  end

  test "a transaction on an account the owner can no longer see is left out" do
    Account.stubs(:accessible_by).returns(Account.none)

    body = PurchaseMailer.with(purchase: @purchase).matched.text_part.body.decoded

    refute_includes body, "Starbucks"
  end

  test "matched names the transaction" do
    body = PurchaseMailer.with(purchase: @purchase).matched.text_part.body.decoded

    assert_includes body, "Starbucks"
    assert_includes body, routes.purchase_url(@purchase, host: "example.com")
  end

  test "needs_matching links to the purchase to pick the payment" do
    purchase = purchases(:allegro_awaiting)
    purchase.update!(status: :needs_matching)

    mail = PurchaseMailer.with(purchase:).needs_matching

    assert_equal [ @user.email ], mail.to
    assert_includes mail.text_part.body.decoded, routes.purchase_url(purchase, host: "example.com")
  end

  test "unmatched links to the purchases waiting for a match" do
    purchase = purchases(:allegro_awaiting)
    purchase.update!(status: :unmatched)

    body = PurchaseMailer.with(purchase:).unmatched.text_part.body.decoded

    assert_includes body, routes.purchases_url(tab: "to_match", host: "example.com")
  end

  test "rejected gives the model's reason and the email subject" do
    purchase = purchases(:allegro_awaiting)
    purchase.update!(status: :rejected, ai_metadata: { "raw_output" => { "not_order_reason" => "Shipping notification" }, "subject" => "Your package has shipped" })
    purchase.flag!(:not_an_order)

    body = PurchaseMailer.with(purchase:).rejected.text_part.body.decoded

    assert_includes body, "Shipping notification"
    assert_includes body, "Your package has shipped"
  end

  test "rejected as a duplicate links the existing purchase" do
    purchase = purchases(:allegro_awaiting)
    purchase.update!(status: :rejected)
    purchase.flag!(:duplicate, purchase_id: @purchase.id)

    body = PurchaseMailer.with(purchase:).rejected.text_part.body.decoded

    assert_includes body, routes.purchase_url(@purchase, host: "example.com")
  end

  test "rejected as a duplicate of a purchase the user can't open has no link to it" do
    purchase = purchases(:allegro_awaiting)
    others = Purchase.create!(family: purchase.family, user: users(:family_member), source: :email, status: :awaiting_payment,
                              merchant: "Allegro", order_number: "A-77", currency: "USD")
    purchase.update!(status: :rejected)
    purchase.flag!(:duplicate, purchase_id: others.id)

    mail = PurchaseMailer.with(purchase:).rejected

    refute_includes mail.text_part.body.decoded, routes.purchase_url(others, host: "example.com")
    refute_includes mail.html_part.body.decoded, routes.purchase_url(others, host: "example.com")
  end

  test "rejected as a duplicate of another member's order it can't see says a member forwarded it" do
    other = Purchase.create!(family: @user.family, user: users(:family_member), source: :email, status: :awaiting_payment,
                             merchant: "Amazon.com", order_number: "112-1234567-1234567")
    purchase = purchases(:allegro_awaiting)
    purchase.update!(status: :rejected)
    purchase.flag!(:duplicate, purchase_id: other.id)

    mail = PurchaseMailer.with(purchase:).rejected

    [ mail.text_part, mail.html_part ].each do |part|
      assert_includes part.body.decoded, I18n.t("purchase_mailer.rejected.duplicate_of_member")
      refute_includes part.body.decoded, I18n.t("purchase_mailer.rejected.duplicate")
    end
  end

  test "failed names the email it couldn't read" do
    purchase = purchases(:allegro_awaiting)
    purchase.update!(status: :failed, merchant: nil, ai_metadata: { "subject" => "Fwd: Your order 123" })

    mail = PurchaseMailer.with(purchase:).failed

    [ mail.text_part, mail.html_part ].each { assert_includes _1.body.decoded, "Fwd: Your order 123" }
  end

  test "a payment whose transaction the owner can no longer see is still reported as linked" do
    Account.stubs(:accessible_by).returns(Account.none)

    %i[processed matched].each do |action|
      body = PurchaseMailer.with(purchase: @purchase).public_send(action).text_part.body.decoded
      assert_includes body, I18n.t("purchase_mailer.linked"), action
    end
  end

  test "failed never shows the provider's error message" do
    purchase = purchases(:allegro_awaiting)
    purchase.update!(status: :failed, error: "secret upstream detail")

    mail = PurchaseMailer.with(purchase:).failed

    refute_includes mail.text_part.body.decoded, "secret upstream detail"
    refute_includes mail.html_part.body.decoded, "secret upstream detail"
  end

  test "nothing about a purchase is sent once its owner has turned preview features off" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    assert_no_emails do
      %i[processed matched failed].each { PurchaseMailer.with(purchase: @purchase).public_send(_1).deliver_now }
    end
    assert_emails(1) { PurchaseMailer.with(user: @user).preview_required.deliver_now }
  end

  test "a status notice is dropped when the purchase has left that status by delivery" do
    assert_no_emails do
      PurchaseMailer.with(purchase: @purchase).unmatched.deliver_now
      PurchaseMailer.with(purchase: @purchase).needs_matching.deliver_now
    end
    assert_emails(1) { PurchaseMailer.with(purchase: @purchase).matched.deliver_now }

    @purchase.update!(status: :awaiting_payment)
    assert_emails(1) { PurchaseMailer.with(purchase: @purchase).processed.deliver_now }
  end

  test "preview_required points at the preferences" do
    mail = PurchaseMailer.with(user: @user).preview_required

    assert_equal [ @user.email ], mail.to
    assert_includes mail.text_part.body.decoded, routes.settings_preferences_url(host: "example.com")
  end

  test "uses the user's locale when set" do
    @user.update!(locale: "pl")

    expected = I18n.with_locale(:pl) do
      I18n.t("purchase_mailer.processed.subject", merchant: "Amazon.com", total: Money.new(BigDecimal("10"), "USD").format)
    end

    I18n.with_locale(:en) do
      assert_equal expected, PurchaseMailer.with(purchase: @purchase).processed.subject
    end
    assert_not_equal "$10.00", expected.split(", ").last
  end

  private
    # Not included: under eager loading its test_* route helpers would run as tests.
    def routes = Rails.application.routes.url_helpers
end
