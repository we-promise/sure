require "test_helper"

class RefundsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper, SqlQueryCapture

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
    assert_not_includes names, "After the refund"
    assert_select "#refund_purchases", text: /Likely match/
    # Only purchases that can be picked are suggested.
    assert_not_includes names, "Old hidden purchase"
    # A smaller purchase can be chosen: the confirm step offers the part that fits.
    assert_includes names, "Coffee"
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: @purchase.id)

    # A search finds the excluded one, with the reason.
    get new_transaction_refund_path(@refund, q: "Old hidden")
    assert_select "#refund_purchases", text: /Excluded/
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: excluded.id), count: 0
  end

  test "a transfer isn't suggested in the picker but a search finds it with the reason" do
    leg = create_transaction(account: accounts(:credit_card), name: "Card payment", amount: 300, date: 3.days.ago.to_date)
    other = create_transaction(account: accounts(:depository), name: "Card payment", amount: -300, date: 3.days.ago.to_date)
    Transfer.create!(inflow_transaction: other.transaction, outflow_transaction: leg.transaction, status: "confirmed")

    get new_transaction_refund_path(@refund)
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: leg.id), count: 0
    assert_not_includes css_select("#refund_purchases p.font-medium").map { |node| node.text.strip }, "Card payment"

    get new_transaction_refund_path(@refund, q: "Card payment")
    assert_select "#refund_purchases", text: /#{I18n.t("refunds.purchases.blocked.transfer")}/
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: leg.id), count: 0
  end

  test "the picker shows what purchases were refunded and refuses one with nothing left" do
    full = create_transaction(account: accounts(:credit_card), name: "Fully refunded order", amount: 50, date: 6.days.ago.to_date)
    full_refund = create_transaction(account: accounts(:depository), name: "Order refund", amount: -50, date: 5.days.ago.to_date)
    Refund.link!(refund: full_refund.transaction, purchase: full.transaction)
    partly_refund = create_transaction(account: accounts(:depository), name: "Part refund", amount: -150, date: 4.days.ago.to_date)
    Refund.link!(refund: partly_refund.transaction, purchase: @purchase.transaction)

    # Before a search, the fully refunded purchase isn't suggested.
    get new_transaction_refund_path(@refund)

    names = css_select("#refund_purchases p.font-medium").map { |node| node.text.strip }
    assert_not_includes names, "Fully refunded order"
    labels = css_select("#refund_purchases [data-testid=refund-purchase-label]").map { |node| node.text.squish }
    assert_includes labels, "Partly refunded -$200.00"
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: @purchase.id)
    amounts = css_select("#refund_purchases p.text-sm.privacy-sensitive").map { |node| node.text.squish }
    assert_includes amounts, "-$50.00"

    # A search finds it, with the reason it can't be picked.
    get new_transaction_refund_path(@refund, q: "Fully refunded")

    labels = css_select("#refund_purchases [data-testid=refund-purchase-label]").map { |node| node.text.squish }
    assert_includes labels, "Fully refunded -$50.00"
    assert_select "#refund_purchases", text: /Already fully refunded/
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: full.id), count: 0
    amounts = css_select("#refund_purchases p.text-sm.privacy-sensitive").map { |node| node.text.squish }
    assert_includes amounts, "$0.00"
  end

  test "new doesn't reveal that a purchase was refunded into an account the user can't see" do
    hidden = create_transaction(account: accounts(:investment), name: "Hidden refund", amount: -200, date: 4.days.ago.to_date)
    Refund.link!(refund: hidden.transaction, purchase: @purchase.transaction)
    User.any_instance.stubs(:accessible_accounts).returns(Account.where(id: [ accounts(:depository).id, accounts(:credit_card).id ]))

    get new_transaction_refund_path(@refund, q: @purchase.name)

    assert_response :success
    assert_select "#refund_purchases a[href=?]", new_transaction_refund_path(@refund, purchase_id: @purchase.id)
    assert_select "#refund_purchases", text: /Already fully refunded/, count: 0
  end

  test "a refund the user can't see doesn't change which purchases are likely matches" do
    purchase = create_transaction(account: accounts(:credit_card), name: "Bookshop", amount: 200, date: 5.days.ago.to_date)
    Refund.link!(refund: create_transaction(account: accounts(:depository), amount: -50, date: 3.days.ago.to_date).transaction, purchase: purchase.transaction)
    refund = create_transaction(account: accounts(:depository), name: "Bookshop", amount: -160, date: 2.days.ago.to_date)
    likely = -> { Refund::PurchaseSearch.new(refund: refund.transaction, user: @user).results.find { |result| result.entry == purchase }.likely }
    User.any_instance.stubs(:accessible_accounts).returns(Account.where(id: [ accounts(:depository).id, accounts(:credit_card).id ]))
    assert_not likely.call

    hidden = create_transaction(account: accounts(:investment), amount: -20, date: 4.days.ago.to_date)
    Refund.link!(refund: hidden.transaction, purchase: purchase.transaction)
    assert_not likely.call
  end

  test "the picker finds purchases by tag and shows their tags" do
    party = @user.family.tags.create!(name: "Party", color: "#e99537")
    drinks = @user.family.tags.create!(name: "Party drinks", color: "#4da568")
    tagged = create_transaction(account: accounts(:credit_card), name: "Supermarket", amount: 120, date: 5.days.ago.to_date)
    tagged.transaction.update!(tag_ids: [ party.id, drinks.id ])
    create_transaction(account: accounts(:credit_card), name: "Hardware store", amount: 90, date: 5.days.ago.to_date)
    other = create_transaction(account: accounts(:credit_card), name: "Bookshop", amount: 95, date: 5.days.ago.to_date)
    other.transaction.update!(tag_ids: [ @user.family.tags.create!(name: "Books", color: "#4da568").id ])

    get new_transaction_refund_path(@refund, q: "party")

    names = css_select("#refund_purchases p.font-medium").map { |node| node.text.strip }
    assert_equal [ "Supermarket" ], names, "found once by its tags, and nothing with another tag or none"
    shown = css_select("#refund_purchases [data-testid=refund-purchase-tags]").map { |node| node.text.squish }
    assert_includes [ [ "Party Party drinks" ], [ "Party drinks Party" ] ], shown, "both tags, in any order"
    assert_select "[data-testid=refund-purchase-tags] [title='Party drinks'] .truncate", text: "Party drinks"
  end

  test "the rest of a refund linked in part can be linked with Preview features off" do
    @refund.split!([ { name: "Linked", amount: -50 }, { name: "Rest", amount: -30 } ])
    linked, rest = @refund.child_entries.order(:amount).to_a
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get new_transaction_refund_path(rest)
    assert_redirected_to root_path

    Refund.link!(refund: linked.transaction, purchase: @purchase.transaction)
    get new_transaction_refund_path(rest)
    assert_response :success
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
    assert_select "div", text: /Only \$50\.00 of this refund fits what.s left on the purchase/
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
    assert RejectedRefund.exists?(inflow_transaction_id: @refund.entryable_id, outflow_transaction_id: @purchase.entryable_id), "an unlinked pair isn't suggested again"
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

  test "an edit that takes a refunded purchase below its refunds saves, and the drawer warns" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    patch transaction_path(@purchase), params: { entry: { amount: 50, nature: "outflow" } }
    assert_equal 50, @purchase.reload.amount

    get transaction_path(@purchase)
    assert_match "The refunds come to more than the purchase", response.body
  end

  test "unlink removes only the link the user saw" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    assert_no_difference -> { Refund.count } do
      delete transaction_refund_path(@refund, refund_id: SecureRandom.uuid)
    end
    assert_response :not_found
  end

  test "unlink is offered only to a user who can edit both sides" do
    loan = accounts(:loan)
    loan.update!(owner: users(:family_member))
    share = loan.account_shares.create!(user: @user, permission: "read_only")
    purchase = create_transaction(account: loan, name: "Shared purchase", amount: 300, date: 5.days.ago.to_date)
    Refund.link!(refund: @refund.transaction, purchase: purchase.transaction)

    { "read_only" => 0, "full_control" => 1 }.each do |permission, count|
      share.update!(permission: permission)
      [ @refund, purchase ].each do |entry|
        get transaction_path(entry)
        assert_select "form[action='#{transaction_refund_path(@refund, refund_id: @refund.transaction.reload.refund_as_inflow.id)}']", count: count
      end
    end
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
    assert_select "div", text: /a refund in an account you can't see/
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

  test "an edit to a purchase refreshes the drawer's refund section" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    patch transaction_path(@purchase), params: { entry: { amount: 300, nature: "outflow" } }, as: :turbo_stream

    assert_response :success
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

  test "the drawer marks incoming money as a refund with no purchase, and takes the mark off" do
    get transaction_url(@refund)
    assert_select "input[type=checkbox][name='entry[entryable_attributes][kind]'][value=refund]"
    # Each toggle's label must reach its own checkbox, not the one-time toggle's.
    toggle_ids = css_select("input[type=checkbox][name='entry[entryable_attributes][kind]']").map { |box| box["id"] }
    assert_equal 2, toggle_ids.uniq.size
    toggle_ids.each { |id| assert_select "label[for='#{id}']", count: 1 }
    get transaction_url(@purchase)
    assert_select "input[name='entry[entryable_attributes][kind]'][value=refund]", count: 0

    patch transaction_url(@refund), params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @refund.entryable_id, kind: "refund" } } }
    assert @refund.transaction.reload.refund?

    get transactions_url
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)} [data-refund-badge=refund]", text: /Refund/
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)} [data-refund-badge=refund] s", count: 0

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get transaction_url(@refund)
    assert_select "input[name='entry[entryable_attributes][kind]'][value=refund]"
    assert_select "input[name='entry[entryable_attributes][kind]'][value=one_time]", count: 0

    patch transaction_url(@refund), params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @refund.entryable_id, kind: "standard" } } }
    assert @refund.transaction.reload.standard?
    get transaction_url(@refund)
    assert_select "input[name='entry[entryable_attributes][kind]'][value=refund]", count: 0
  end

  test "each kind toggle is named by its own title" do
    get transaction_url(@refund)

    { "one_time" => /One-time/, "refund" => /Refund/ }.each do |kind, name|
      box = css_select("input[type=checkbox][name='entry[entryable_attributes][kind]'][value=#{kind}]").sole
      assert_match name, css_select("##{box["aria-labelledby"]}").sole.text
      assert_select "##{box["aria-describedby"]}", count: 1
    end
  end

  test "marking a one-time income as a refund redraws both toggles" do
    @refund.transaction.update!(kind: "one_time")

    patch transaction_url(@refund), as: :turbo_stream, params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @refund.entryable_id, kind: "refund" } } }

    assert @refund.transaction.reload.refund?
    assert_select "turbo-stream[action=replace][target='#{ActionView::RecordIdentifier.dom_id(@refund, :kind_toggles)}']", count: 1 do |streams|
      html = streams.first.to_s
      assert_no_match(/value="one_time"/, html)
      assert_match(/value="refund"[^>]*checked/, html)
    end
  end

  test "a form opened before Preview was turned off can't mark a refund" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    patch transaction_url(@refund), params: { entry: { notes: "Kept", entryable_type: "Transaction", entryable_attributes: { id: @refund.entryable_id, kind: "refund" } } }
    assert_equal [ "standard", "Kept" ], [ @refund.transaction.reload.kind, @refund.reload.notes ]

    assert_difference "Entry.count", 1 do
      post transactions_url, params: { entry: { account_id: @refund.account_id, name: "New refund", date: Date.current, amount: 10, nature: "inflow", currency: "USD",
                                                entryable_type: "Transaction", entryable_attributes: { kind: "refund" } } }
    end
    assert_equal "standard", Entry.find_by!(name: "New refund").transaction.kind
  end

  test "a split's parts are marked as refunds, not the split itself" do
    part, other = @refund.split!([ { name: "Returned", amount: @refund.amount / 2 }, { name: "Paid", amount: @refund.amount / 2 } ])

    get transaction_url(@refund)
    assert_select "input[name='entry[entryable_attributes][kind]'][value=refund]", count: 0
    patch transaction_url(@refund), params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @refund.entryable_id, kind: "refund" } } }
    assert_equal %w[standard standard standard], [ @refund, part, other ].map { |entry| Transaction.find(entry.entryable_id).kind }

    get transaction_url(part)
    assert_select "input[type=checkbox][name='entry[entryable_attributes][kind]']", count: 1
    patch transaction_url(part), params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: part.entryable_id, kind: "refund" } } }
    assert part.transaction.reload.refund?

    Refund.link!(refund: part.transaction, purchase: @purchase.transaction).destroy!
    patch transaction_url(part), params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: part.entryable_id, kind: "standard" } } }
    assert part.transaction.reload.standard?
    patch transaction_url(part), params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: part.entryable_id, kind: "one_time" } } }
    assert part.transaction.reload.standard?
  end

  test "editing a split keeps each part's refund mark" do
    returned, paid = @refund.split!([ { name: "Returned", amount: @refund.amount / 2 }, { name: "Paid", amount: @refund.amount / 2 } ])
    returned.transaction.update!(kind: "refund")

    get edit_transaction_split_url(@refund)
    assert_select "input[type=hidden][name$='[part_id]'][value='#{returned.id}']", count: 1

    half = @refund.amount.abs / 2
    patch transaction_split_url(@refund), params: { split: { splits: {
      "0" => { part_id: paid.id, name: "Renamed paid", amount: half },
      "1" => { part_id: returned.id, name: "Renamed returned", amount: half - 1 },
      "2" => { name: "New part", amount: 1 }
    } } }
    assert_equal({ "Renamed paid" => "standard", "Renamed returned" => "refund", "New part" => "standard" },
                 @refund.child_entries.reload.to_h { |part| [ part.name, part.transaction.kind ] })

    # An edit with no part ids, as through the API, goes by name and amount.
    @refund.resplit!([ { name: "Renamed returned", amount: 1 - half, notes: "x" }, { name: "All else", amount: -1 - half } ])
    assert_equal({ "Renamed returned" => "refund", "All else" => "standard" },
                 @refund.child_entries.reload.to_h { |part| [ part.name, part.transaction.kind ] })
  end

  test "equal parts of a split each keep their own kind when it is edited without part ids" do
    half = @refund.amount / 2
    rows = 2.times.map { { name: "Half", amount: half } }
    @refund.split!(rows).first.transaction.update!(kind: "refund")

    @refund.resplit!(rows.map { |row| row.merge(notes: "Edited") })
    assert_equal %w[refund standard], @refund.child_entries.reload.map { |part| part.transaction.kind }.sort

    # A row that names a part takes it before an equal row without an id can.
    refund_part = @refund.child_entries.find { |part| part.transaction.refund? }
    @refund.resplit!([ rows.first, rows.last.merge(part_id: refund_part.id, notes: "Named") ])
    assert_equal({ nil => "standard", "Named" => "refund" }, @refund.child_entries.reload.to_h { |part| [ part.notes, part.transaction.kind ] })
  end

  test "the picker looks up what is left on refunded purchases once" do
    refunded = lambda do |index|
      purchase = create_transaction(account: @purchase.account, amount: 300 + index, date: @purchase.date, name: "Pool #{index}")
      Refund.link!(refund: create_transaction(account: @refund.account, amount: -10, date: @refund.date).transaction, purchase: purchase.transaction)
    end
    count = -> { capture_sql_queries { Refund::PurchaseSearch.new(refund: @refund.transaction, user: @user).results }.count { |sql| sql.include?('FROM "refunds"') } }
    refunded.call(0)
    before = count.call
    4.times { |index| refunded.call(index + 1) }

    assert_equal before, count.call
  end

  test "the picker looks up split purchases once, however many it ranks" do
    count = -> { capture_sql_queries { get new_transaction_refund_url(@refund) }.count { |sql| sql.include?('"entries"."parent_entry_id"') } }
    before = count.call
    5.times { |i| create_transaction(account: @purchase.account, amount: 300 + i, date: @purchase.date, name: "Pool #{i}") }

    assert_equal before, count.call
  end

  test "account and merchant pages load linked refunds' purchases in one go" do
    merchant = merchants(:amazon)
    link = lambda do |index|
      purchase = create_transaction(account: @purchase.account, amount: 20, date: 3.days.ago.to_date, name: "Bought #{index}", merchant: merchant, category: @clothing)
      refund = create_transaction(account: @refund.account, amount: -20, date: Date.current, name: "Back #{index}", merchant: merchant)
      Refund.link!(refund: refund.transaction, purchase: purchase.transaction)
    end
    link.call(0)
    urls = [ account_url(@refund.account), merchant_url(merchant) ]
    count = -> { urls.map { |url| capture_sql_queries { get url }.count { |sql| sql.include?('"refunds"."inflow_transaction_id" =') } } }
    count.call
    before = count.call
    4.times { |i| link.call(i + 1) }

    assert_equal before, count.call
  end

  test "a linked refund has no refund toggle: it is unlinked first" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    get transaction_url(@refund)

    assert_select "input[name='entry[entryable_attributes][kind]']", count: 0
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

  test "a refund larger than what's left offers to link the part that fits" do
    big = create_transaction(account: accounts(:depository), name: "Big refund", amount: -250, date: 2.days.ago.to_date)

    get new_transaction_refund_path(big, purchase_id: @purchase.id)
    assert_match "Only $200.00 of this refund fits what&#39;s left on the purchase. The refund will be split", response.body
    assert_select "button[name='refund[fitting_part]']", text: "Link $200.00"

    post transaction_refund_path(big), params: { refund: { purchase_entry_id: @purchase.id, fitting_part: css_select("button[name='refund[fitting_part]']").sole["value"] } }

    linked = big.reload.child_entries.find_by!(amount: -200)
    rest = big.child_entries.find_by!(amount: -50)
    assert_equal @purchase.transaction, linked.transaction.refund_as_inflow.outflow_transaction

    # The dialog carries on with the rest, and refreshes the page when closed.
    assert_redirected_to new_transaction_refund_path(rest)
    follow_redirect!
    assert_match "Linked $200.00 to #{@purchase.name}. $50.00 of the refund is left", response.body
    assert_select "dialog[data-ds--dialog-reload-on-close-value=true]"
    assert_select "input[name=q]"
  end

  test "a part that no longer matches the amount on the button is asked for again" do
    earlier = create_transaction(account: accounts(:depository), name: "Earlier refund", amount: -150, date: 2.days.ago.to_date)
    link = Refund.link!(refund: earlier.transaction, purchase: @purchase.transaction)
    big = create_transaction(account: accounts(:depository), name: "Big refund", amount: -300, date: 1.day.ago.to_date)
    get new_transaction_refund_path(big, purchase_id: @purchase.id)
    offered = css_select("button[name='refund[fitting_part]']").sole["value"]
    assert_equal "50.0 USD", offered
    link.destroy!

    [ offered, "1", "200.0 EUR", "junk USD" ].each do |value|
      assert_no_difference [ "Entry.count", "Refund.count" ] do
        post transaction_refund_path(big), params: { refund: { purchase_entry_id: @purchase.id, fitting_part: value } }
      end
    end

    follow_redirect!
    assert_select "p", text: /has changed/
    assert_select "button[name='refund[fitting_part]']", text: "Link $200.00"
  end

  test "a foreign refund over the cap is offered in part when the cap counts an excluded refund" do
    excluded = create_transaction(account: accounts(:depository), name: "Excluded refund", amount: -120, date: 2.days.ago.to_date)
    Refund.link!(refund: excluded.transaction, purchase: @purchase.transaction)
    excluded.update!(excluded: true)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 1.day.ago.to_date, rate: 1.0)
    euro = create_transaction(account: accounts(:depository), name: "Euro refund", amount: -140, currency: "EUR", date: 1.day.ago.to_date)

    get new_transaction_refund_path(euro, purchase_id: @purchase.id)

    assert_select "button[name='refund[fitting_part]'][value='80.0 EUR']", count: 1
    assert_select "button", text: I18n.t("refunds.confirm.submit")
  end

  test "linking the part that fits when nothing fits any more stays in the dialog with the reason" do
    big = create_transaction(account: accounts(:depository), name: "Big refund", amount: -300, date: 1.day.ago.to_date)
    other = create_transaction(account: accounts(:depository), name: "Earlier refund", amount: -200, date: 1.day.ago.to_date)
    Refund.link!(refund: other.transaction, purchase: @purchase.transaction)

    post transaction_refund_path(big), params: { refund: { purchase_entry_id: @purchase.id, fitting_part: "200.0 USD" } }

    assert_redirected_to new_transaction_refund_path(big, purchase_id: @purchase.id)
    assert_nil big.reload.transaction.refund_as_inflow
    follow_redirect!
    assert_select "p", text: /#{Regexp.escape(I18n.t("activerecord.errors.models.refund.attributes.base.nothing_fits"))}/
  end

  private
    def hover_rows(entry)
      css_select("##{ActionView::RecordIdentifier.dom_id(entry)} [data-testid=refund-hover-row]").map { |node| node.text.squish }
    end
end
