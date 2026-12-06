require "test_helper"

class RefundsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    @purchase = create_transaction(amount: 1000, category: categories(:one))
    @refund = create_transaction(amount: -800)
  end

  test "an existing refund can be cleared after exclusion" do
    @refund.transaction.mark_as_refund!(purchase: @purchase.transaction)
    @refund.update!(excluded: true)

    get transaction_path(@refund)

    assert_response :success
    assert_includes response.body, I18n.t("refunds.clear")
  end

  test "marks an incoming transaction as a linked partial refund" do
    post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id } }

    assert_redirected_to transaction_path(@refund)
    assert @refund.transaction.reload.refund?
    assert_equal @purchase.transaction, @refund.transaction.refund_of
    assert_equal(-800, @refund.reload.amount)
  end

  test "supports an unlinked refund and undo" do
    post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: "" } }
    assert @refund.transaction.reload.refund?
    delete transaction_refund_path(@refund)
    assert @refund.transaction.reload.standard?
  end

  test "preview gate prevents classification" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id } }
    assert_redirected_to root_path
    assert @refund.transaction.reload.standard?
  end

  test "rejects inaccessible purchases" do
    account = families(:empty).accounts.create!(name: "Private", balance: 1000, currency: "USD", accountable: Depository.new)
    purchase = create_transaction(account: account)
    post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: purchase.id } }
    assert_response :not_found
    assert @refund.transaction.reload.standard?
  end

  test "rejects an outflow without modifying it" do
    post transaction_refund_path(@purchase), params: { refund: { purchase_entry_id: "" } }
    assert_redirected_to transaction_path(@purchase)
    assert @purchase.transaction.reload.standard?
  end

  test "read-only share member cannot link a refund to a purchase on an account they cannot write" do
    member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    purchase_account = @user.family.accounts.create!(name: "OwnerPurchase", currency: "USD", balance: 0, owner: @user, accountable: Depository.new)
    purchase = create_transaction(account: purchase_account, amount: 1000, category: categories(:one))
    purchase_account.account_shares.create!(user: member, permission: "read_only")
    member_account = member.family.accounts.create!(name: "Member", currency: "USD", balance: 0, owner: member, accountable: Depository.new)
    sign_in member
    credit = create_transaction(account: member_account, amount: -800)

    post transaction_refund_path(credit), params: { refund: { purchase_entry_id: purchase.id } }

    assert_response :not_found
    assert credit.transaction.reload.standard?
    assert_nil credit.transaction.reload.refund_of_id

    # The owner's purchase is not blocked by a refund-linked attempt.
    assert_nothing_raised { purchase.update!(excluded: true); purchase.update!(excluded: false) }
  end

  test "read only account shares cannot mark refunds" do
    sign_in member = users(:family_member)
    member.update!(preferences: member.preferences.merge("preview_features_enabled" => true))
    credit = create_transaction(account: accounts(:credit_card), amount: -800)
    post transaction_refund_path(credit), params: { refund: { purchase_entry_id: "" } }
    assert_redirected_to transactions_path
    assert credit.transaction.reload.standard?
  end

  test "editing a linked refund preserves its current purchase selection" do
    @refund.transaction.mark_as_refund!(purchase: @purchase.transaction)
    get new_transaction_refund_path(@refund)
    assert_response :success
    assert_select "input[name='refund[purchase_entry_id]'][value=?]", @purchase.id
    assert_select "form[data-turbo-frame='_top']"
  end

  test "refund overview submits inflow direction when editing the displayed amount" do
    @refund.transaction.mark_as_refund!
    get transaction_path(@refund)
    assert_select "input[type='hidden'][name='entry[nature]'][value='inflow']:not([id])"
    assert_select "#entry_nature", count: 1
    assert_select "select#entry_nature[disabled]"
    patch transaction_path(@refund), params: { entry: { name: "Return credit", amount: "800", nature: "inflow" } }
    assert_equal "Return credit", @refund.reload.name
    assert_equal(-800, @refund.amount)
    assert @refund.transaction.reload.refund?
  end

  test "refund cannot be turned into a recurring income series" do
    @refund.transaction.mark_as_refund!
    assert_no_difference "RecurringTransaction.count" do
      post mark_as_recurring_transaction_path(@refund.transaction)
    end
    assert_redirected_to transactions_path
  end

  test "renders purchase selection and net cost details" do
    get new_transaction_refund_path(@refund)
    assert_response :success
    assert_select "input[name='refund[purchase_entry_id]']"
    @refund.transaction.mark_as_refund!(purchase: @purchase.transaction)
    get transaction_path(@purchase)
    assert_response :success
    assert_select "[data-testid='purchase-net-cost']", text: /200/
    assert_select "a.privacy-sensitive[href=?]", transaction_path(@refund)
  end

  test "purchase picker excludes pending transfer legs" do
    inflow = create_transaction(account: accounts(:credit_card), amount: -1000)
    Transfer.create!(inflow_transaction: inflow.transaction,
      outflow_transaction: @purchase.transaction, status: "pending")

    get new_transaction_refund_path(@refund)

    assert_response :success
    assert_select "[role='option'][data-value=?]", @purchase.id, count: 0

    post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id } }
    assert_redirected_to transaction_path(@refund)
    assert @refund.transaction.reload.standard?
    assert_nil @refund.transaction.refund_of_id
  end

  test "purchase search filters by name and preserves the search text" do
    @purchase.update!(name: "Matching purchase")
    other_purchase = create_transaction(name: "Other purchase")

    get new_transaction_refund_path(@refund), params: { search: "Matching" }

    assert_response :success
    assert_select "input[name='search'][value='Matching']"
    assert_select "[role='option'][data-value=?]", @purchase.id
    assert_select "[role='option'][data-value=?]", other_purchase.id, count: 0
  end

  test "non-string purchase searches are ignored" do
    [ [ "Transaction" ], { name: "Transaction" } ].each do |search|
      get new_transaction_refund_path(@refund), params: { search: search }

      assert_response :success
      assert_select "input[name='search']" do |inputs|
        assert_empty inputs.first["value"].to_s
      end
      assert_select "[role='option'][data-value=?]", @purchase.id
    end
  end
end
