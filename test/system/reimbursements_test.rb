require "application_system_test_case"

class ReimbursementsTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    @bill = create_transaction(amount: 90, name: "Group dinner", account: accounts(:depository), category: categories(:food_and_drink))
    @repayment = create_transaction(amount: -60, name: "Repayment from Sam", account: accounts(:depository))
  end

  test "groups a repayment with an expense and ungroups it" do
    visit new_transaction_reimbursement_path(@bill)

    within "dialog" do
      check dom_id(@repayment, :reimbursement)
      click_button I18n.t("reimbursements.new.submit")
    end

    assert_text I18n.t("reimbursements.create.success")
    assert @bill.reload.split_parent?
    assert @repayment.reload.excluded?

    visit transaction_path(@repayment)

    within "dialog" do
      assert_text I18n.t("reimbursements.summary.title")
      click_button I18n.t("reimbursements.summary.ungroup")
    end
    within "#confirm-dialog" do
      click_button I18n.t("reimbursements.summary.ungroup")
    end

    assert_text I18n.t("reimbursements.destroy.success")
    assert_not @bill.reload.split_parent?
    assert_not @repayment.reload.excluded?
  end

  private
    def dom_id(record, prefix)
      ActionView::RecordIdentifier.dom_id(record, prefix)
    end
end
