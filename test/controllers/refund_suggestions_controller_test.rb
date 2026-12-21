require "test_helper"

class RefundSuggestionsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @family = @user.family
    @clothing = @family.categories.create!(name: "Suggestion clothing", color: "#111111")
    @purchase = create_transaction(account: accounts(:credit_card), name: "Zalando", amount: 80, date: 10.days.ago.to_date, category: @clothing)
    @refund = create_transaction(account: accounts(:depository), name: "Zalando", amount: -80, date: 2.days.ago.to_date)
    @suggestion = Refund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "pending")
  end

  test "the list row's pill and the drawer open the dialog at the suggested purchase" do
    enable_preview
    dialog = new_transaction_refund_path(@refund, purchase_id: @purchase.id)

    get transactions_path
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund.transaction, :refund_suggestion_match)}" do
      assert_select "a[href=?][data-turbo-frame=modal]", dialog, text: "Refund?"
      assert_select "form[action=?]", transaction_refund_suggestion_path(@refund, refund_id: @suggestion.id), count: 1
    end
    assert_select "[role=tooltip]", text: /Looks like a refund of Zalando: \$80\.00 in #{Regexp.escape(accounts(:credit_card).name)}/

    get transaction_path(@refund)
    assert_select "a[href=?]", dialog
  end

  test "linking the suggested purchase in the dialog accepts it, also with the preview off" do
    assert_not @user.preview_features_enabled?
    get new_transaction_refund_path(@refund, purchase_id: @purchase.id)
    assert_select "form[action=?]", transaction_refund_suggestion_path(@refund, refund_id: @suggestion.id), text: I18n.t("refunds.confirm.not_a_refund")
    assert_select "a[href=?]", new_transaction_refund_path(@refund), text: I18n.t("refunds.confirm.choose_another")

    post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id } }

    link = @refund.transaction.reload.refund_as_inflow
    assert link.confirmed?
    assert_equal @purchase.transaction, link.outflow_transaction
    assert_equal @clothing, @refund.transaction.category
  end

  test "the check mark links only the suggestion its row showed" do
    enable_preview
    check = -> { post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: @purchase.id, suggested_amount: "80.0 USD" } } }
    changed = I18n.t("activerecord.errors.models.refund.attributes.base.suggestion_changed")

    @refund.update!(amount: -50)
    check.call
    assert_equal changed, flash[:alert]
    assert @suggestion.reload.pending?

    @refund.update!(amount: -80)
    @suggestion.destroy!
    check.call
    assert_equal changed, flash[:alert]
    assert_nil @refund.transaction.reload.refund_as_inflow

    Refund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "pending")
    check.call
    assert @refund.transaction.reload.refund_as_inflow.confirmed?
  end

  test "without a suggestion the dialog stays behind the preview" do
    @suggestion.destroy!
    get new_transaction_refund_path(@refund)
    assert_redirected_to root_path
  end

  test "turning down remembers the pair" do
    delete transaction_refund_suggestion_path(@refund, refund_id: @suggestion.id)

    assert_redirected_to transactions_path
    assert_not Refund.exists?(@suggestion.id)
    assert RejectedRefund.exists?(inflow_transaction_id: @refund.entryable_id, outflow_transaction_id: @purchase.entryable_id)
  end

  test "turning down a pair that fits a transfer offers it as one" do
    @purchase.update!(date: 4.days.ago.to_date)

    delete transaction_refund_suggestion_path(@refund, refund_id: @suggestion.id)

    assert @refund.transaction.reload.transfer.pending?
  end

  test "a member who can't see the purchase sees no suggestion and can't answer it" do
    member = users(:family_member)
    sign_in member
    AccountShare.where(account: accounts(:credit_card), user: member).destroy_all
    AccountShare.find_or_create_by!(account: accounts(:depository), user: member) { |share| share.permission = "full_control" }

    get transactions_path
    assert_select "[data-testid='refund-suggestion-pill']", count: 0

    answer = lambda do |**params|
      delete transaction_refund_suggestion_path(@refund, **params)
      [ response.status, response.location, flash[:alert] ]
    end
    hidden = [ answer.call, answer.call(refund_id: @suggestion.id) ]
    assert @suggestion.reload.pending?

    # The same answer as with no suggestion at all.
    @suggestion.destroy!
    assert_equal [ answer.call, answer.call(refund_id: @suggestion.id) ], hidden
    assert_equal I18n.t("refund_suggestions.gone"), flash[:alert]
  end

  test "answering a suggestion that is already gone says so" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)

    delete transaction_refund_suggestion_path(@refund, refund_id: @suggestion.id)
    assert_equal I18n.t("refund_suggestions.gone"), flash[:alert]
    assert @refund.transaction.reload.refund?
  end

  test "a member with read-only access sees no pill" do
    member = users(:family_member)
    sign_in member
    [ accounts(:credit_card), accounts(:depository) ].each do |account|
      AccountShare.where(account: account, user: member).destroy_all
      AccountShare.create!(account: account, user: member, permission: "read_only")
    end

    get transactions_path
    assert_select "##{ActionView::RecordIdentifier.dom_id(@refund)}", text: /Refund\?/, count: 0
  end

  test "a refund with a suggestion can still be linked by hand to another purchase" do
    enable_preview
    other = create_transaction(account: accounts(:credit_card), name: "Other shop", amount: 120, date: 5.days.ago.to_date)

    get new_transaction_refund_path(@refund, purchase_id: other.id)
    assert_select "form[action*=refund_suggestion]", count: 0
    assert_select "button", text: I18n.t("refunds.confirm.submit")

    post transaction_refund_path(@refund), params: { refund: { purchase_entry_id: other.id } }
    assert_equal other.transaction, @refund.transaction.reload.refund_as_inflow.outflow_transaction
    assert @refund.transaction.refund_as_inflow.confirmed?
  end


  private
    def enable_preview
      @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    end
end
