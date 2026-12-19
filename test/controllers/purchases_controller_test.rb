require "test_helper"

class PurchasesControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    sign_in @user
    @awaiting = purchases(:allegro_awaiting)
    @matched = linked_fixture_purchase
  end

  test "needs preview features" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get purchases_url

    assert_redirected_to root_path
  end

  test "lists the user's purchases" do
    get purchases_url

    assert_response :success
    assert_includes response.body, purchase_path(@awaiting)
    assert_includes response.body, purchase_path(@matched)
  end

  test "the list opens with this month's summary" do
    travel_to Date.new(2026, 11, 17) do
      @matched.update!(ordered_on: Date.new(2026, 11, 2), total: 42)
      @awaiting.update!(ordered_on: Date.new(2026, 10, 1))

      get purchases_url

      assert_select "[data-testid=purchases-summary]" do
        assert_select "*", text: /\$42\.00/
        assert_select "*", text: /Allegro/
      end
    end
  end

  test "groups purchases by month, newest first, with undated ones last" do
    @matched.update!(ordered_on: Date.new(2026, 11, 2))
    @awaiting.update!(ordered_on: Date.new(2026, 10, 5))
    Purchase.create!(family: @user.family, user: @user, source: :email, status: :failed)

    get purchases_url

    headers = css_select("[data-testid=purchase-month]").map { _1.text.squish }
    assert_equal 3, headers.size
    assert_match "November 2026", headers[0]
    assert_match "October 2026", headers[1]
    assert_match "No date", headers[2]
  end

  test "a row leads with what was bought and how many more items" do
    @matched.items.create!(name: "Milk", amount: 0, position: 1)

    get purchases_url

    assert_select "a[href='#{purchase_path(@matched)}']", text: /Coffee beans\s*\+1/
  end

  test "a shop with a known domain shows its Brandfetch logo" do
    Setting.stubs(:brand_fetch_client_id).returns("test-client")
    @awaiting.update!(merchant_domain: "allegro.pl")

    get purchases_url

    assert_select "a[href='#{purchase_path(@awaiting)}'] img[src^='https://cdn.brandfetch.io/allegro.pl/icon']"
  end

  test "without Brandfetch a shop gets its initial instead of a broken image" do
    Setting.stubs(:brand_fetch_client_id).returns(nil)
    @awaiting.update!(merchant_domain: "allegro.pl")

    get purchases_url

    assert_select "a[href='#{purchase_path(@awaiting)}'] img", count: 0
    assert_select "a[href='#{purchase_path(@awaiting)}']", text: /A/
  end

  test "a shop's initial takes the size of its avatar, like an account's" do
    Setting.stubs(:brand_fetch_client_id).returns(nil)

    get purchases_url
    assert_select "a[href='#{purchase_path(@awaiting)}'] span.text-xs", text: "A"

    get purchase_url(@awaiting)
    assert_select "[data-testid=purchase-header] span.text-sm", text: "A"
  end

  test "a purchase in a currency nobody knows still shows, with its amount as read" do
    @awaiting.update!(currency: "ZL", total: BigDecimal("12.50"), shipping_cost: BigDecimal("1"))
    @awaiting.items.create!(name: "Mug", amount: BigDecimal("11.50"), position: 0)

    get purchases_url
    assert_response :success
    assert_includes response.body, "12.5 ZL"

    get purchase_url(@awaiting)
    assert_response :success

    get new_purchase_link_url(@awaiting)
    assert_response :success
  end

  test "the to-match tab lists only purchases waiting for a payment" do
    get purchases_url(tab: "to_match")

    assert_includes response.body, purchase_path(@awaiting)
    refute_includes response.body, purchase_path(@matched)
  end

  test "searches item names" do
    get purchases_url(q: "coffee")

    assert_includes response.body, purchase_path(@matched)
    refute_includes response.body, purchase_path(@awaiting)
  end

  test "shows a purchase with its items and transaction" do
    get purchase_url(@matched)

    assert_response :success
    assert_includes response.body, "Coffee beans"
    assert_includes response.body, "Starbucks"
  end

  test "the purchase page leads with the shop's logo and lists its details" do
    get purchase_url(@matched)

    assert_select "[data-testid=purchase-header] span.size-12"
    assert_select "dl dt", text: "Payment"
    assert_select "dl dt", text: "Order number"
    assert_select "dl dd", text: "A-1000"
  end

  test "items show their quantity and category colour" do
    @matched.items.create!(name: "Mugs", quantity: 2, amount: 0, position: 1)
    category = categories(:food_and_drink)

    get purchase_url(@matched)

    assert_select "li", text: /2×\s*Mugs/
    assert_select "[data-testid=item-category]", text: /#{Regexp.escape(category.name)}/ do
      assert_select "span[style*='#{category.color}']"
    end
  end

  test "the payment card shows the linked transaction with its account" do
    entry = @matched.linked_transaction.entry

    get purchase_url(@matched)

    assert_select "[data-testid=purchase-payment]" do
      assert_select "a[href='#{transaction_path(entry)}']", text: /#{Regexp.escape(entry.account.name)}/
    end
  end

  test "a purchase whose transaction keeps the user's category offers the order's categories" do
    hold_back_categories

    get purchase_url(@matched)

    assert_select "[data-testid=purchase-payment]" do
      assert_select "*", text: /You set this transaction's category yourself/
      assert_select "form[action='#{apply_categories_purchase_path(@matched)}']"
    end
  end

  test "an owner who can only read the paying account gets no payment actions" do
    hold_back_categories
    account = @user.family.accounts.create!(name: "Member's card", balance: 0, currency: "USD", accountable: Depository.new, owner: users(:family_member))
    account.account_shares.create!(user: @user, permission: "read_only")
    entry = @matched.linked_transaction.entry
    entry.update_column(:account_id, account.id)

    get purchase_url(@matched)

    assert_select "[data-testid=purchase-payment]" do
      assert_select "a[href='#{transaction_path(entry)}']"
      assert_select "form[action='#{purchase_link_path(@matched)}']", count: 0
      assert_select "form[action='#{apply_categories_purchase_path(@matched)}']", count: 0
    end
  end

  test "the owner can unlink a payment on an account they can change" do
    get purchase_url(@matched)

    assert_select "[data-testid=purchase-payment] form[action='#{purchase_link_path(@matched)}']"
  end

  test "every payment method has a label" do
    %i[en pl].each do |locale|
      Purchase.payment_methods.each_key do |method|
        assert I18n.exists?("purchases.payment_methods.#{method}", locale), "#{locale}: #{method}"
      end
    end
  end

  test "applying the order's categories replaces the user's category" do
    hold_back_categories

    post apply_categories_purchase_url(@matched)

    assert_redirected_to purchase_path(@matched)
    assert_equal categories(:food_and_drink), @matched.linked_transaction.reload.category
  end

  test "categories that can't be applied say so" do
    hold_back_categories
    Purchase.any_instance.stubs(:apply_categories!).raises(Purchase::LinkError, "The transaction can't be split")

    post apply_categories_purchase_url(@matched)

    assert_redirected_to purchase_path(@matched)
    assert_equal I18n.t("purchases.apply_categories.not_applied"), flash[:alert]
  end

  test "applied categories leave nothing to offer" do
    get purchase_url(@matched)

    assert_select "form[action='#{apply_categories_purchase_path(@matched)}']", count: 0
  end

  test "a scanned receipt's photo is shown on its purchase" do
    purchase = receipt_purchase
    purchase.receipt_scan.file.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")

    get purchase_url(purchase)

    assert_select "[data-testid=purchase-receipt] img[src*='receipt.jpg']"
  end

  test "a receipt shows its transaction but can't be unlinked, relinked or recategorized" do
    purchase = receipt_purchase
    entry = purchase.linked_transaction.entry
    transaction = purchase.linked_transaction
    transaction.update!(category: @user.family.categories.create!(name: "Shopping", color: "#000000"))
    transaction.lock_attr!(:category_id)

    get purchase_url(purchase)

    assert_select "[data-testid=purchase-payment]" do
      assert_select "a[href='#{transaction_path(entry)}']"
      assert_select "form[action='#{purchase_link_path(purchase)}']", count: 0
      assert_select "a[href='#{new_purchase_link_path(purchase)}']", count: 0
      assert_select "form[action='#{dismiss_purchase_path(purchase)}']", count: 0
      assert_select "form[action='#{apply_categories_purchase_path(purchase)}']", count: 0
    end
  end

  test "a receipt's categories aren't replaced from the purchase page" do
    purchase = receipt_purchase
    Purchase.any_instance.expects(:apply_categories!).never

    post apply_categories_purchase_url(purchase)

    assert_redirected_to purchase_path(purchase)
    assert_equal I18n.t("purchases.apply_categories.not_applied"), flash[:alert]
  end

  test "a receipt still being read shows as reading, with no total yet" do
    purchase = receipt_purchase(status: "processing", merchant: nil, total: nil)

    get purchases_url
    assert_select "a[href='#{purchase_path(purchase)}']", text: /#{I18n.t("purchases.statuses.processing")}/

    get purchase_url(purchase)
    assert_select "[data-testid=purchase-header]", text: /—/
    assert_select "[data-testid=purchase-header]", text: /#{I18n.t("purchases.statuses.processing")}/
    assert_includes response.body, I18n.t("purchases.show.being_read")
  end

  test "a receipt whose uploader left the family still shows to those who see its account" do
    purchase = receipt_purchase
    purchase.update_column(:user_id, nil)
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    sign_in member

    get purchase_url(purchase)

    assert_response :success
    assert_includes response.body, "Corner Grocer"
    assert_select "pre.privacy-sensitive", count: 0
  end

  test "an emailed receipt shows its photo and PDF" do
    @matched.receipt_files.attach(io: StringIO.new("jpeg"), filename: "receipt.jpg", content_type: "image/jpeg")
    @matched.receipt_files.attach(io: StringIO.new("%PDF-1.4"), filename: "invoice.pdf", content_type: "application/pdf")

    get purchase_url(@matched)

    assert_select "[data-testid=purchase-receipt]" do
      assert_select "img.privacy-sensitive[src*='receipt.jpg']"
      assert_select "a[href*='invoice.pdf']", text: /invoice\.pdf/
    end
  end

  test "a purchase without a receipt has no receipt card" do
    get purchase_url(@matched)

    assert_select "[data-testid=purchase-receipt]", count: 0
  end

  test "another member's unlinked purchase is not found" do
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    sign_in member

    get purchase_url(@awaiting)

    assert_response :not_found
  end

  test "the list takes the chosen page size" do
    12.times { |i| Purchase.create!(family: @user.family, user: @user, source: :email, status: :awaiting_payment, merchant: "Shop #{i}", ordered_on: Date.current) }

    get purchases_url(per_page: 10)

    assert_response :success
    assert_equal 10, css_select("a[href^='/purchases/']").map { _1["href"] }.grep(%r{\A/purchases/[0-9a-f-]{36}\z}).uniq.size
  end

  test "dismiss stops matching" do
    post dismiss_purchase_url(@awaiting)

    assert_redirected_to purchase_url(@awaiting)
    assert_equal "dismissed", @awaiting.reload.status
  end

  test "dismiss leaves a matched purchase linked" do
    post dismiss_purchase_url(@matched)

    assert_redirected_to purchase_url(@matched)
    assert_equal I18n.t("purchases.dismiss.not_open"), flash[:alert]
    assert @matched.reload.matched?
  end

  test "a purchase waiting for its payment offers linking and dismissing" do
    get purchase_url(@awaiting)

    assert_select "a[href='#{new_purchase_link_path(@awaiting)}']"
    assert_select "form[action='#{dismiss_purchase_path(@awaiting)}']"
  end

  test "a dismissed purchase can still be linked but not dismissed again" do
    @awaiting.update!(status: :dismissed)

    get purchase_url(@awaiting)

    assert_select "a[href='#{new_purchase_link_path(@awaiting)}']"
    assert_select "form[action='#{dismiss_purchase_path(@awaiting)}']", count: 0
  end

  test "a matched purchase offers neither linking nor dismissing" do
    get purchase_url(@matched)

    assert_select "a[href='#{new_purchase_link_path(@matched)}']", count: 0
    assert_select "form[action='#{dismiss_purchase_path(@matched)}']", count: 0
  end

  test "reprocess restarts a failed email purchase only" do
    @awaiting.original_email.attach(io: StringIO.new("From: a@b.c\r\n\r\nOrder"), filename: "order.eml", content_type: "message/rfc822")
    @awaiting.update!(status: :failed)

    assert_enqueued_with(job: Ai::GenerationJob) { post reprocess_purchase_url(@awaiting) }
    assert_equal "processing", @awaiting.reload.status

    assert_no_enqueued_jobs(only: Ai::GenerationJob) { post reprocess_purchase_url(@matched) }
  end

  test "a failed email without its original offers no read-again button" do
    @awaiting.update!(status: :failed)

    get purchase_url(@awaiting)

    assert_response :success
    assert_select "form[action='#{reprocess_purchase_path(@awaiting)}']", count: 0
  end

  test "a member who can only see a failed purchase gets no read-again button" do
    @matched.original_email.attach(io: StringIO.new("From: a@b.c\r\n\r\nOrder"), filename: "order.eml", content_type: "message/rfc822")
    @matched.update!(status: :failed)
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    accounts(:depository).account_shares.find_by(user: member).update!(permission: "read_only")
    sign_in member

    get purchase_url(@matched)

    assert_response :success
    assert_select "form[action='#{reprocess_purchase_path(@matched)}']", count: 0
  end

  test "the original email downloads as an attachment, never inline" do
    @awaiting.original_email.attach(io: StringIO.new("From: a@b.c\r\n\r\n<script>x</script>"), filename: "order.eml", content_type: "message/rfc822")

    get original_email_purchase_url(@awaiting)

    assert_response :success
    assert_match(/\Aattachment/, response.headers["Content-Disposition"])
    assert_equal "message/rfc822", response.media_type
  end

  test "a receipt purchase has no original email to download" do
    purchase = receipt_purchase
    purchase.original_email.attach(io: StringIO.new("From: a@b.c\r\n\r\nOrder"), filename: "order.eml", content_type: "message/rfc822")

    get original_email_purchase_url(purchase)

    assert_response :not_found
  end

  test "the AI output is shown escaped" do
    @matched.update!(ai_metadata: { "raw_output" => { "notes" => "<script>alert(1)</script>" } })

    get purchase_url(@matched)

    refute_includes response.body, "<script>alert(1)</script>"
    assert_includes response.body, "&lt;script&gt;"
    assert_select "pre.privacy-sensitive", text: /notes/
  end

  test "only the purchase's owner sees the AI metadata with the email subject" do
    @matched.update!(ai_metadata: { "model" => "gpt-test", "subject" => "Order to 1 Home Street" })
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))

    get purchase_url(@matched)
    assert_includes response.body, "1 Home Street"

    sign_in member
    get purchase_url(@matched)

    assert_response :success
    assert_includes response.body, @matched.merchant
    refute_includes response.body, "1 Home Street"
    assert_select "pre.privacy-sensitive", count: 0
  end

  test "only the purchase's owner can download the original email" do
    @matched.original_email.attach(io: StringIO.new("From: a@b.c\r\n\r\nhome address"), filename: "order.eml", content_type: "message/rfc822")
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    sign_in member

    get original_email_purchase_url(@matched)

    assert_response :not_found
  end

  test "a date filter sent as a list or a hash is ignored" do
    get purchases_url(start_date: [ "2026-01-01" ], end_date: { "x" => "2026-01-02" })

    assert_response :success
    assert_includes response.body, purchase_path(@awaiting)
  end

  test "filters by order date from the page" do
    get purchases_url(start_date: @awaiting.ordered_on.iso8601, end_date: @awaiting.ordered_on.iso8601)

    assert_includes response.body, purchase_path(@awaiting)
    refute_includes response.body, purchase_path(@matched)
    assert_select "input[type=date][name=start_date][value='#{@awaiting.ordered_on.iso8601}']"
    assert_select "input[type=date][name=end_date]"
  end

  test "the mismatch warning shows the numbers" do
    @matched.update!(review_reasons: [ { "reason" => "items_mismatch", "expected" => "62.63", "actual" => "80.0",
                                         "items" => "73.58", "shipping" => "0.0", "discount" => "10.95" } ])

    get purchase_url(@matched)

    assert_includes response.body, "$73.58"
    assert_includes response.body, "$10.95"
    assert_includes response.body, "$80.00"
    assert_select ".privacy-sensitive", text: /\$73\.58/
  end

  test "with nothing to match the summary doesn't claim every order is paid" do
    Purchase.where(id: @awaiting.id).update_all(status: "dismissed")

    get purchases_url

    assert_includes response.body, I18n.t("purchases.summary.to_match_none")
  end

  private
    def receipt_purchase(status: "completed", **reading)
      entry = create_transaction(account: accounts(:depository), amount: 50, date: Date.current, name: "Corner Grocer")
      attach_receipt(entry, status:, merchant: "Corner Grocer", total: 50, currency: "USD", **reading).purchase
    end

    def hold_back_categories
      transaction = @matched.linked_transaction
      transaction.update!(category: @user.family.categories.create!(name: "Shopping", color: "#000000"))
      transaction.lock_attr!(:category_id)
    end
end
