require "test_helper"

class AutoMatchesControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in users(:family_admin)
    @family = families(:dylan_family)
  end

  test "index lists pending auto-matched transfers for the family" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!

    get auto_matches_url
    assert_response :success
    assert_select "tr##{ActionView::RecordIdentifier.dom_id(outflow_entry.transaction.transfer)}" do
      assert_select "a[href='#{new_transaction_transfer_match_path(outflow_entry)}'][data-turbo-frame=modal]", text: I18n.t("auto_matches.table.review")
    end
  end

  test "index does not include transfers already confirmed" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!
    outflow_entry.transaction.transfer.confirm!

    get auto_matches_url
    assert_response :success
    assert_select "tr##{ActionView::RecordIdentifier.dom_id(outflow_entry.transaction.transfer)}", false
  end

  test "index shows the year of a past-year match and how far apart its legs are" do
    outflow_entry = create_transaction(date: 2.years.ago.to_date, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: outflow_entry.date + 3.days, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!

    get auto_matches_url
    assert_response :success

    row = "tr##{ActionView::RecordIdentifier.dom_id(outflow_entry.transaction.transfer)}"
    assert_select row, text: /#{Regexp.escape(I18n.l(inflow_entry.date, format: :short_with_year))}/
    assert_select row, text: /#{Regexp.escape(I18n.t("auto_matches.table.days_apart", count: 3))}/
  end

  test "index excludes matches where the outflow account is private to another family member" do
    # other_asset is owned by family_admin and not shared with family_member;
    # depository is shared with family_member (full_control).
    outflow_entry = create_transaction(date: Date.current, account: accounts(:other_asset), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: -500)
    @family.auto_match_transfers!

    sign_in users(:family_member)
    get auto_matches_url
    assert_response :success
    assert_select "tr##{ActionView::RecordIdentifier.dom_id(outflow_entry.transaction.transfer)}", false
  end

  # Regression: the bulk-select <form> used to wrap the whole table,
  # including each row's own Confirm/Reject button_to form. Nested <form>
  # elements are invalid HTML -- browsers flatten them, which merged every
  # row's authenticity_token into the outer form and made clicking an
  # individual Confirm/Reject button submit the *bulk* form instead,
  # raising ActionController::InvalidAuthenticityToken in production.
  test "index does not nest the per-row confirm/reject forms inside the bulk-select form" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!

    get auto_matches_url
    assert_response :success

    doc = Nokogiri::HTML::Document.parse(response.body)
    bulk_form = doc.at_css("form[action='#{bulk_update_auto_matches_path}']")
    assert_not_nil bulk_form
    assert_empty bulk_form.css("form"), "no <form> should be nested inside the bulk-update form"

    row = doc.at_css("tr##{ActionView::RecordIdentifier.dom_id(outflow_entry.transaction.transfer)}")
    row_forms = row.css("form")
    assert_equal 2, row_forms.size, "expected the row's own confirm and reject forms"
    assert row_forms.all? { |f| f["action"].start_with?(transfer_path(outflow_entry.transaction.transfer)) },
      "the per-row confirm/reject forms should still target the transfer"
  end

  test "update_settings disables auto match" do
    patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "true" }
    assert_redirected_to auto_matches_url
    assert @family.reload.auto_match_transfers_disabled?
  end

  test "update_settings is refused for a member and keeps pending suggestions" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!
    transfer = outflow_entry.transaction.reload.transfer

    sign_in users(:family_member)
    patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "true" }

    assert_redirected_to accounts_url
    assert_not @family.reload.auto_match_transfers_disabled?
    assert Transfer.exists?(transfer.id)
  end

  test "update_settings is refused for a guest" do
    users(:family_member).update!(role: "guest")
    sign_in users(:family_member)

    patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "true" }

    assert_redirected_to accounts_url
    assert_not @family.reload.auto_match_transfers_disabled?
  end

  test "index renders the toggle read-only for a member" do
    sign_in users(:family_member)
    get auto_matches_url

    assert_response :success
    assert_select "form[action='#{update_settings_auto_matches_path}']", false
    assert_select "input#auto_match_transfers_enabled[disabled]"
  end

  test "update_settings keeps auto match on when cleaning up a suggestion fails" do
    create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!
    Transfer.any_instance.stubs(:destroy!).raises(ActiveRecord::RecordNotDestroyed.new("boom"))

    assert_raises(ActiveRecord::RecordNotDestroyed) do
      patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "true" }
    end

    assert_not @family.reload.auto_match_transfers_disabled?
  end

  test "bulk update notices use the Polish few form" do
    I18n.with_locale(:pl) do
      assert_equal "Potwierdzono 2 przelewy", I18n.t("auto_matches.bulk_update.bulk_confirmed", count: 2)
      assert_equal "Odrzucono 3 przelewy", I18n.t("auto_matches.bulk_update.bulk_rejected", count: 3)
    end
  end

  test "bulk update confirms the selected matches and applies their transfer kinds" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!
    transfer = outflow_entry.transaction.reload.transfer

    patch bulk_update_auto_matches_url, params: { status: "confirmed", transfer_ids: [ transfer.id ] }

    assert_redirected_to auto_matches_url
    assert transfer.reload.confirmed?
    assert_equal "cc_payment", outflow_entry.transaction.reload.kind
    assert_equal "funds_movement", inflow_entry.transaction.reload.kind
  end

  test "bulk update rejects the selected matches" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!
    transfer = outflow_entry.transaction.reload.transfer

    patch bulk_update_auto_matches_url, params: { status: "rejected", transfer_ids: [ transfer.id ] }

    assert_not Transfer.exists?(transfer.id)
    assert RejectedTransfer.exists?(inflow_transaction_id: inflow_entry.transaction.id, outflow_transaction_id: outflow_entry.transaction.id)
  end

  test "bulk update skips a match that was resolved after the list was loaded" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    @family.auto_match_transfers!
    transfer = outflow_entry.transaction.reload.transfer

    # A concurrent request resolves the match between loading and locking it.
    Transfer.any_instance.stubs(:pending?).returns(false)
    Transfer.any_instance.expects(:reject!).never

    patch bulk_update_auto_matches_url, params: { status: "rejected", transfer_ids: [ transfer.id ] }

    assert_redirected_to auto_matches_url
    assert Transfer.exists?(transfer.id)
  end

  test "update_settings re-enables auto match" do
    @family.update!(auto_match_transfers_disabled: true)

    patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "false" }
    assert_redirected_to auto_matches_url
    assert_not @family.reload.auto_match_transfers_disabled?
  end

  test "update_settings enqueues an immediate match scan when re-enabling" do
    @family.update!(auto_match_transfers_disabled: true)

    assert_enqueued_with(job: AutoMatchTransfersJob, args: [ @family ]) do
      patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "false" }
    end
  end

  test "update_settings does not enqueue a match scan when disabling" do
    assert_no_enqueued_jobs(only: AutoMatchTransfersJob) do
      patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "true" }
    end
  end

  test "update_settings does not enqueue a match scan when the setting doesn't change" do
    assert_no_enqueued_jobs(only: AutoMatchTransfersJob) do
      patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "false" }
    end
  end

  # cleanup_pending_auto_matches! used to match every Transfer.pending for
  # the family, so disabling the toggle would also destroy a pending transfer
  # that arrived with a kind already set by an import path
  # (Family::DataImporter, Demo::Generator) -- not a genuine auto-match
  # suggestion.
  test "update_settings disabling destroys genuine pending auto-matches but preserves imported pending transfers with a kind already set" do
    genuine_outflow = create_transaction(date: Date.current, account: accounts(:depository), amount: 500, kind: "standard")
    genuine_inflow = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500, kind: "standard")
    @family.auto_match_transfers!
    genuine_transfer = genuine_outflow.transaction.reload.transfer
    assert genuine_transfer.present? && genuine_transfer.pending?

    imported_outflow = create_transaction(date: Date.current, account: accounts(:depository), amount: 700, kind: "investment_contribution")
    imported_inflow = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -700, kind: "funds_movement")
    imported_transfer = Transfer.create!(inflow_transaction: imported_inflow.transaction, outflow_transaction: imported_outflow.transaction)
    assert imported_transfer.pending?

    patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "true" }

    assert_not Transfer.exists?(genuine_transfer.id)
    assert Transfer.exists?(imported_transfer.id)
    assert_equal "investment_contribution", imported_outflow.transaction.reload.kind
    assert_equal "funds_movement", imported_inflow.transaction.reload.kind
  end

  test "index lists refund suggestions with review, link and not a refund, and no bulk confirm" do
    suggestion = create_refund_suggestion

    get auto_matches_url

    assert_select "tr##{ActionView::RecordIdentifier.dom_id(suggestion)}" do
      assert_select "a[href=?][data-turbo-frame=modal]", new_transaction_refund_path(suggestion.refund_entry, purchase_id: suggestion.purchase_entry.id)
      assert_select "form[action=?]", transaction_refund_suggestion_path(suggestion.refund_entry, refund_id: suggestion.id), count: 1
      assert_select "form[action=?]", transaction_refund_path(suggestion.refund_entry), count: 1 do
        assert_select "input[name='refund[purchase_entry_id]'][value=?]", suggestion.purchase_entry.id
        assert_select "input[name='refund[suggested_amount]'][value='80.0 USD']"
      end
      assert_select "input[type=checkbox]", count: 0
    end
  end

  test "index leaves out a refund suggestion the user can't answer" do
    suggestion = create_refund_suggestion(purchase_account: accounts(:other_asset))

    sign_in users(:family_member)
    get auto_matches_url

    assert_response :success
    assert_select "tr##{ActionView::RecordIdentifier.dom_id(suggestion)}", count: 0
  end

  test "refunds sit in their own tab, which page links and settings return to" do
    get auto_matches_url
    assert_select "[role=tab]", count: 0

    suggestion = create_refund_suggestion
    refund = create_transaction(date: 1.day.ago.to_date, account: accounts(:depository), amount: -30, name: "Shoes")
    purchase = create_transaction(date: 5.days.ago.to_date, account: accounts(:depository), amount: 30, name: "Shoes")
    Refund.create!(inflow_transaction: refund.transaction, outflow_transaction: purchase.transaction, status: "pending")

    get auto_matches_url
    assert_select "[role=tab][aria-selected=true]", text: /Transfers/
    assert_select "[role=tab]", text: "Refunds (2)"

    AutoMatchesController.any_instance.stubs(:safe_per_page).returns(1)
    get auto_matches_url(tab: "transfers")
    assert_select "[role=tabpanel] a[href*='refunds_page=2'][href*='tab=refunds']"

    get auto_matches_url(tab: "refunds", refunds_page: 2)
    assert_select "[role=tab][aria-selected=true]", text: "Refunds (2)"
    assert_select "tr##{ActionView::RecordIdentifier.dom_id(suggestion)}"

    patch update_settings_auto_matches_url, params: { refund_suggestions_enabled: "true" }
    assert_redirected_to auto_matches_url(tab: "refunds")
  end

  test "the refund setting shows with preview features, or while it is on" do
    get auto_matches_url
    assert_select "input[type=checkbox]#suggest_refunds", count: 0

    @family.update!(refund_suggestions_enabled: true)
    get auto_matches_url
    assert_select "input[type=checkbox]#suggest_refunds[checked]"

    @family.update!(refund_suggestions_enabled: false)
    enable_preview_features
    get auto_matches_url
    assert_select "input[type=checkbox]#suggest_refunds"
  end

  test "each toggle submits its own position" do
    @family.update!(refund_suggestions_enabled: true)

    get auto_matches_url

    { auto_match_transfers_disabled: %w[true false], refund_suggestions_enabled: %w[false true] }.each do |setting, (off, on)|
      assert_select "input[type=hidden][name=#{setting}]", count: 1 do |fields|
        assert_equal off, fields.first["value"]
      end
      assert_select "input[type=checkbox][name=#{setting}][value=#{on}][checked]"
    end
  end

  test "refund suggestions can only be turned on with preview features, but always off" do
    assert_no_enqueued_jobs(only: AutoMatchRefundsJob) do
      patch update_settings_auto_matches_url, params: { refund_suggestions_enabled: "true" }
    end
    assert_not @family.reload.refund_suggestions_enabled?

    @family.update!(refund_suggestions_enabled: true)
    patch update_settings_auto_matches_url, params: { refund_suggestions_enabled: "false" }
    assert_not @family.reload.refund_suggestions_enabled?
  end

  test "each setting changes on its own" do
    enable_preview_features
    @family.update!(auto_match_transfers_disabled: true)

    assert_enqueued_with(job: AutoMatchRefundsJob) do
      patch update_settings_auto_matches_url, params: { refund_suggestions_enabled: "true" }
    end
    assert @family.reload.refund_suggestions_enabled?
    assert @family.auto_match_transfers_disabled?

    patch update_settings_auto_matches_url, params: { auto_match_transfers_disabled: "false" }
    assert @family.reload.refund_suggestions_enabled?
    assert_not @family.auto_match_transfers_disabled?
  end

  test "a member can't change the refund setting" do
    sign_in users(:family_member)
    patch update_settings_auto_matches_url, params: { refund_suggestions_enabled: "true" }

    assert_not @family.reload.refund_suggestions_enabled?
  end

  private
    def enable_preview_features
      user = users(:family_admin)
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    end

    def create_refund_suggestion(purchase_account: accounts(:credit_card))
      purchase = create_transaction(date: 10.days.ago.to_date, account: purchase_account, amount: 80, name: "Zalando")
      refund = create_transaction(date: 2.days.ago.to_date, account: accounts(:depository), amount: -80, name: "Zalando")
      Refund.create!(inflow_transaction: refund.transaction, outflow_transaction: purchase.transaction, status: "pending")
    end
end
