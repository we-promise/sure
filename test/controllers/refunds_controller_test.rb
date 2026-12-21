require "test_helper"

class RefundsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @clothing = @user.family.categories.create!(name: "Refund test clothing", color: "#111111")
    @purchase = create_transaction(account: accounts(:credit_card), name: "Zalando", amount: 200,
                                   date: 10.days.ago.to_date, category: @clothing)
    @refund = create_transaction(account: accounts(:depository), name: "Zalando refund", amount: -80, date: 2.days.ago.to_date)
  end

  test "linking needs Preview features" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get new_transaction_refund_path(@refund)
    assert_redirected_to root_path

    assert_no_difference -> { Refund.count } do
      post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id } }
    end
  end

  test "new lists the likely purchase first and explains the ones that can't take the refund" do
    create_transaction(account: accounts(:credit_card), name: "Groceries", amount: 300, date: 5.days.ago.to_date)
    excluded = create_transaction(account: accounts(:credit_card), name: "Old hidden purchase", amount: 500, date: 3.days.ago.to_date)
    excluded.update!(excluded: true)
    create_transaction(account: accounts(:credit_card), name: "Coffee", amount: 4, date: 4.days.ago.to_date)
    create_transaction(account: accounts(:credit_card), name: "After the refund", amount: 400, date: Date.current)

    get new_transaction_refund_path(@refund)

    assert_response :success
    names = css_select("#refund_purchases p.font-medium").map { |node| node.text.strip }
    assert_equal "Zalando", names.first
    assert_includes names, "Old hidden purchase"
    assert_not_includes names, "After the refund"
    assert_select "#refund_purchases", text: /Likely match/
    assert_select "#refund_purchases", text: /Excluded/
    assert_select "#refund_purchases", text: /Smaller than this refund/
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: @purchase.id)
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: excluded.id), count: 0
  end

  test "new searches by name" do
    create_transaction(account: accounts(:credit_card), name: "Groceries", amount: 300, date: 5.days.ago.to_date)

    get new_transaction_refund_path(@refund, q: "grocer")

    assert_response :success
    names = css_select("#refund_purchases p.font-medium").map { |node| node.text.strip }
    assert_equal [ "Groceries" ], names
  end

  test "new leaves out purchases in accounts the user may only read" do
    loan = accounts(:loan)
    loan.update!(owner: users(:family_member))
    loan.account_shares.create!(user: @user, permission: "read_only")
    create_transaction(account: loan, name: "Member purchase", amount: 300, date: 5.days.ago.to_date)

    get new_transaction_refund_path(@refund, q: "member")

    assert_select "#refund_purchases", text: /No purchases match your search/
  end

  test "the confirm step shows both transactions as they will read once linked" do
    get new_transaction_refund_path(@refund, purchase_id: @purchase.id)

    assert_response :success
    labels = css_select("[data-testid=refund-card-label]").map { |node| node.text.squish }
    assert_equal [ "Refund", "Partly refunded -$200.00" ], labels
    assert_select "p", text: "-$120.00"
    assert_select "button[type=submit]", text: "Link refund"

    full_refund = create_transaction(account: accounts(:depository), name: "Full refund", amount: -200, date: 2.days.ago.to_date)
    get new_transaction_refund_path(full_refund, purchase_id: @purchase.id)
    assert_equal "Fully refunded -$200.00", css_select("[data-testid=refund-card-label]").last.text.squish
  end

  test "the search step shows the refund being linked" do
    get new_transaction_refund_path(@refund)

    assert_select "[data-testid=refund-card-label]", text: "Refund"
    assert_select "h3", text: "Refund"
    assert_select "p", text: "Zalando refund"
  end

  test "the confirm step explains a refund larger than what is left" do
    other = create_transaction(account: accounts(:depository), name: "Earlier refund", amount: -150, date: 3.days.ago.to_date)
    Refund.link!(refund: other.transaction, purchase: @purchase.transaction)

    get new_transaction_refund_path(@refund, purchase_id: @purchase.id)

    assert_response :success
    assert_select "div", text: /Only \$50\.00 of this purchase is left to refund/
    assert_select "button[type=submit]", text: "Link refund", count: 0
  end

  test "create links the refund and gives it the purchase's category" do
    assert_difference -> { Refund.confirmed.count }, 1 do
      post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id } }
    end

    assert_redirected_to transactions_path
    assert_equal "Refund linked to its purchase", flash[:notice]
    assert_equal @purchase.transaction, @refund.transaction.reload.refund_as_inflow.outflow_transaction
    assert_equal @clothing, @refund.transaction.category
  end

  test "create reports the rule a link breaks" do
    @purchase.update!(date: Date.current)

    assert_no_difference -> { Refund.count } do
      post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id } }
    end

    assert_match(/can't be dated before its purchase/, flash[:alert])
  end

  test "create refuses a refund on an account the user may only read" do
    loan = accounts(:loan)
    loan.update!(owner: users(:family_member))
    loan.account_shares.create!(user: @user, permission: "read_only")
    shared_refund = create_transaction(account: loan, name: "Shared refund", amount: -80, date: 2.days.ago.to_date)

    assert_no_difference -> { Refund.count } do
      post transaction_refund_path(shared_refund), params: { refund: { purchase_entry_id: @purchase.id } }
    end
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "create refuses a purchase on an account the user may only read" do
    loan = accounts(:loan)
    loan.update!(owner: users(:family_member))
    loan.account_shares.create!(user: @user, permission: "read_only")
    shared_purchase = create_transaction(account: loan, name: "Shared purchase", amount: 300, date: 5.days.ago.to_date)

    assert_no_difference -> { Refund.count } do
      post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: shared_purchase.id } }
    end
    assert_response :not_found
  end

  test "destroy unlinks, with or without Preview features" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    assert_difference -> { Refund.count }, -1 do
      delete transaction_refund_path(@refund)
    end

    assert_redirected_to transactions_path
    assert_equal "Refund unlinked", flash[:notice]
    assert Entry.exists?(@refund.id)
    assert Entry.exists?(@purchase.id)
  end

  test "the drawers show both sides of the link" do
    link = Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get transaction_path(@refund)
    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund, :refund)}", text: /Zalando/
    assert_select "form[action=?] button", transaction_refund_path(@refund, refund_id: link.id), text: /Unlink/
    assert_select "a[href=?]", new_transaction_refund_path(@refund), count: 0

    get transaction_path(@purchase)
    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase, :refund)}",
                  text: /Refunded \$80\.00 of \$200\.00 · net cost \$120\.00/
    assert_select "form[action=?] button", transaction_refund_path(@refund, refund_id: link.id), text: /Unlink/
  end

  test "the drawer offers linking only on money coming in, with Preview features" do
    get transaction_path(@refund)
    assert_select "a[href=?]", new_transaction_refund_path(@refund)

    get transaction_path(@purchase)
    assert_select "a[href=?]", new_transaction_refund_path(@purchase), count: 0

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get transaction_path(@refund)
    assert_select "a[href=?]", new_transaction_refund_path(@refund), count: 0
  end

  test "the list marks refunds and refunded purchases" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get transactions_path

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)} [data-refund-badge=refund]", text: /Refund/
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)} p", text: "$0.00"
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)} [data-refund-badge=refund] s", text: "$80.00"
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} p", text: "-$120.00"
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} [data-refund-badge=refunded]", text: /Partly refunded\s+-\$200\.00/
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} [data-refund-badge=refunded] s", text: "-$200.00"
  end

  test "the hover card lists the other side of the link" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    second = create_transaction(account: accounts(:depository), name: "Second refund", amount: -45, date: 1.day.ago.to_date)
    Refund.link!(refund: second.transaction, purchase: @purchase.transaction)

    get transactions_path

    refund_rows = hover_rows(@refund)
    assert_equal 1, refund_rows.size
    assert_match(/Zalando.*#{Regexp.escape(I18n.l(@purchase.date, format: :long))}.*Credit Card.*-\$200\.00/, refund_rows.first)

    purchase_rows = hover_rows(@purchase)
    assert_equal 2, purchase_rows.size
    assert_match(/Zalando refund.*\$80\.00/, purchase_rows.first)
    assert_match(/Second refund.*\$45\.00/, purchase_rows.second)
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} [data-testid=refund-hover-card]", text: /Net cost\s+\$75\.00/

    @purchase.reload.update!(name: "Zalando order 123")
    get transactions_path
    assert_match(/Zalando order 123/, hover_rows(@refund).first)
  end

  test "an account's activity labels its refunded purchases too" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get account_path(accounts(:credit_card))

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} [data-refund-badge=refunded]", text: /Partly refunded/
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} p", text: "-$120.00"
  end

  test "day totals add up what the rows show" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get transactions_path

    assert_select "#entry-group-#{@refund.date}-totals", text: "$0.00"
    assert_select "#entry-group-#{@purchase.date}-totals", text: "-$120.00"
  end

  test "compact day totals add up the compact rows' own amounts" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    @user.update!(preferences: @user.preferences.merge("transactions_compact" => true, "transactions_group_by_date" => true))

    get transactions_path

    assert_select "#entry-group-#{@purchase.date}-totals", text: "-$200.00"
  end

  test "editing a refund refreshes its purchase's net cost in the list" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    get transactions_path

    @refund.reload.update!(amount: -150)
    get transactions_path

    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} p", text: "-$50.00"

    @refund.reload.update!(amount: -200)
    get transactions_path

    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} [data-refund-badge=refunded]", text: /Fully refunded/
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} p", text: "$0.00"
  end

  test "the category picker offers matching a refund on money coming in" do
    get category_dropdown_path(transaction_id: @refund.transaction.id)
    assert_select "a[href=?]", new_transaction_refund_path(@refund), text: /Match refund to purchase/

    get category_dropdown_path(transaction_id: @purchase.transaction.id)
    assert_select "a[href=?]", new_transaction_refund_path(@purchase), count: 0
  end

  test "a linked refund shows its purchase's category read-only and refuses a new one" do
    gifts = @user.family.categories.create!(name: "Refund test gifts", color: "#222222")
    @refund.transaction.update!(category: gifts)
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get transactions_path
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)}", text: /Refund test clothing/
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)}", text: /Refund test gifts/, count: 0

    get transaction_path(@refund)
    assert_select "p", text: /takes the category of the purchase it refunds/

    patch transaction_category_path(@refund), params: { entry: { entryable_attributes: { id: @refund.transaction.id, category_id: gifts.id } } }
    assert_response :unprocessable_entity

    patch transaction_path(@refund), params: { entry: { entryable_attributes: { id: @refund.transaction.id, category_id: gifts.id } } }
    assert_equal @clothing, @refund.transaction.reload.category
  end

  test "changing the purchase's category refreshes its refunds' category cells" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    home = @user.family.categories.create!(name: "Refund test home", color: "#333333")

    patch transaction_category_path(@purchase),
          params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @purchase.transaction.id, category_id: home.id } } },
          as: :turbo_stream

    assert_response :success
    refund_cell = ActionView::RecordIdentifier.dom_id(@refund.transaction, "category_menu_desktop")
    assert_select %(turbo-stream[action=replace][target="#{refund_cell}"]), text: /Refund test home/

    patch transaction_path(@purchase),
          params: { entry: { entryable_attributes: { id: @purchase.transaction.id, category_id: @clothing.id } } },
          as: :turbo_stream
    assert_select %(turbo-stream[action=replace][target="#{refund_cell}"]), text: /Refund test clothing/
  end

  test "a rule leaves a linked refund's category alone" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    gifts = @user.family.categories.create!(name: "Refund test gifts", color: "#222222")
    executor = Rule::ActionExecutor::SetTransactionCategory.new(Rule.new(family: @user.family, resource_type: "transaction"))

    executor.execute(@user.family.transactions.where(id: @refund.transaction.id), value: gifts.id, ignore_attribute_locks: true)

    assert_equal @clothing, @refund.transaction.reload.category
  end

  test "an edit can't take a refunded purchase below what was refunded" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    patch transaction_path(@purchase), params: { entry: { amount: 50, nature: "outflow" } }

    assert_response :unprocessable_entity
    assert_match "already refunded", response.body
    assert_equal 200, @purchase.reload.amount
  end

  test "unlink removes only the link the user saw" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    assert_no_difference -> { Refund.count } do
      delete transaction_refund_path(@refund, refund_id: SecureRandom.uuid)
    end
    assert_response :not_found
  end

  test "a member who can't see the other side sees no link at all" do
    hidden_refund = create_transaction(account: accounts(:other_asset), name: "Private refund", amount: -80, date: 2.days.ago.to_date)
    Refund.link!(refund: hidden_refund.transaction, purchase: @purchase.transaction)
    sign_in users(:family_member)

    get transactions_path
    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} [data-refund-badge]", count: 0
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} p", text: "-$200.00"
    assert_no_match "Private refund", response.body

    get transaction_path(@purchase)
    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase, :refund)}", count: 0
    assert_no_match "Private refund", response.body
    assert_no_match "leaves its refunds out of reports", response.body
    assert_no_match "linked to a refund", response.body
  end

  test "a category change sends no stream for a refund the user can't see" do
    purchase = create_transaction(account: accounts(:depository), name: "Shared purchase", amount: 200, date: 10.days.ago.to_date)
    hidden_refund = create_transaction(account: accounts(:other_asset), name: "Private refund", amount: -80, date: 2.days.ago.to_date)
    Refund.link!(refund: hidden_refund.transaction, purchase: purchase.transaction)
    sign_in users(:family_member)

    patch transaction_category_path(purchase),
          params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: purchase.transaction.id, category_id: @clothing.id } } },
          as: :turbo_stream

    assert_response :success
    assert_no_match hidden_refund.transaction.id, response.body
    assert_equal @clothing, hidden_refund.transaction.reload.category
  end

  test "a cap error names no amount that includes a refund the user can't see" do
    purchase = create_transaction(account: accounts(:depository), name: "Shared purchase", amount: 200, date: 10.days.ago.to_date)
    Refund.link!(refund: create_transaction(account: accounts(:other_asset), amount: -150, date: 3.days.ago.to_date).transaction,
                 purchase: purchase.transaction)
    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    refund = create_transaction(account: accounts(:depository), name: "Member refund", amount: -80, date: 2.days.ago.to_date)
    sign_in member

    get new_transaction_refund_path(refund, purchase_id: purchase.id)

    assert_response :success
    assert_select "div", text: /more than what's left to refund/
    assert_no_match "$50.00", response.body
  end

  test "the confirm step leaves the net cost as is for a refund dated after today" do
    later = create_transaction(account: accounts(:depository), name: "Later refund", amount: -80, date: 3.days.from_now.to_date)
    @purchase.update!(date: 1.day.ago.to_date)

    get new_transaction_refund_path(later, purchase_id: @purchase.id)

    assert_response :success
    assert_select "p", text: "-$200.00"
    assert_no_match "$120.00", response.body
  end

  test "an excluded or future-dated refund doesn't lower the net cost shown" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    @refund.update!(excluded: true)
    later = create_transaction(account: accounts(:depository), name: "Later refund", amount: -30, date: 3.days.from_now.to_date)
    Refund.link!(refund: later.transaction, purchase: @purchase.transaction)

    get transactions_path(q: { start_date: 30.days.ago.to_date, end_date: 10.days.from_now.to_date })
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase)} p", text: "-$200.00"

    get transaction_path(@purchase)
    assert_select "##{ActionView::RecordIdentifier.dom_id(@purchase, :refund)}", text: /Refunded \$0\.00 of \$200\.00 · net cost \$200\.00/
  end

  test "refunds in another currency that come to more than the purchase are flagged" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 2.days.ago.to_date, rate: 1.1)
    euro_refund = create_transaction(account: accounts(:depository), name: "Euro refund", amount: -190, currency: "EUR", date: 2.days.ago.to_date)

    get new_transaction_refund_path(euro_refund, purchase_id: @purchase.id)
    assert_match "come to more than the purchase", response.body

    Refund.link!(refund: euro_refund.transaction, purchase: @purchase.transaction)
    get transaction_path(@purchase)
    assert_match "come to more than the purchase", response.body
  end

  test "an edit to a refund redraws its purchase's row" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    patch transaction_path(@refund), params: { entry: { amount: 150, nature: "inflow" } }, as: :turbo_stream

    assert_response :success
    assert_select "turbo-stream[action=replace][target=?]", ActionView::RecordIdentifier.dom_id(@purchase) do
      assert_select "template", text: /-\$50\.00/
    end
  end

  test "an edit to a refund leaves its purchase's compact row alone" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    @user.update!(preferences: @user.preferences.merge("transactions_compact" => true))

    patch transaction_path(@refund), params: { entry: { amount: 150, nature: "inflow" } }, as: :turbo_stream

    assert_response :success
    assert_select "turbo-stream[action=replace][target=?]", ActionView::RecordIdentifier.dom_id(@purchase), count: 0
  end

  test "an edit to a purchase refreshes the drawer's refund section and clears an earlier error" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    patch transaction_path(@purchase), params: { entry: { amount: 300, nature: "outflow" } }, as: :turbo_stream

    assert_response :success
    assert_select "turbo-stream[action=update][target=?]", ActionView::RecordIdentifier.dom_id(@purchase, :errors)
    assert_select "turbo-stream[action=update][target=?]", ActionView::RecordIdentifier.dom_id(@purchase, :refund) do
      assert_select "template", text: /\$220\.00/
    end
  end

  test "the search lists a split purchase with the reason it can't be picked" do
    split = create_transaction(account: accounts(:credit_card), name: "Split order", amount: 300, date: 5.days.ago.to_date)
    split.split!([ { name: "Part one", amount: 100 }, { name: "Part two", amount: 200 } ])

    get new_transaction_refund_path(@refund, q: "Split order")

    assert_match "Split, choose one of its parts", response.body
  end

  test "the list summary adds up the rows: the purchase at its net cost, the refund in neither" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get transactions_path(q: { search: "Zalando" })

    assert_select "#total-expense", text: "$120.00"
    assert_select "#total-income", text: "$0.00"
  end

  test "the Refund type filter lists linked refunds and the summary shows what they gave back" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get transactions_path(q: { search: "Zalando", types: [ "refund" ] })

    assert_select "#total-transactions", text: "1"
    assert_select "#total-income", text: "$80.00"
    assert_match "Refunds", css_select("#total-income").first.parent.text
  end

  test "the Refund type filter is offered only with Preview features" do
    get filters_transactions_path
    assert_select "[data-filter-name=refund]"

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get filters_transactions_path

    assert_select "[data-filter-name=income]"
    assert_select "[data-filter-name=refund]", count: 0
  end

  private
    def hover_rows(entry)
      css_select("##{ActionView::RecordIdentifier.dom_id(entry)} [data-testid=refund-hover-row]").map { |node| node.text.squish }
    end
end
