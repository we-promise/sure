require "application_system_test_case"

class HoldingClassificationTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)

    @holding = holdings(:one)
  end

  test "a security is classified in the drawer, then reset after a confirmation" do
    with_self_hosting do
      visit account_path(@holding.account, tab: "holdings")
      open_classification_section
      select "Equity", from: I18n.t("securities.classification.asset_class_label")
      fill_in I18n.t("securities.classification.sector_label"), with: "Technology"
      click_on I18n.t("securities.classification.save")

      assert_text I18n.t("securities.classification.saved")
      assert_equal %w[equity Technology manual], @holding.security.reload.slice(:asset_class, :sector, :classification_source).values

      open_classification_section
      click_on I18n.t("securities.classification.reset")
      within("#confirm-dialog") { find("button[value=confirm]").click }

      assert_text I18n.t("securities.classification.reset_done")
      assert_not @holding.security.reload.classification_locked?
    end
  end

  private
    def open_classification_section
      find("a[href='#{holding_path(@holding)}']", match: :first).click
      # The section heading is upper-cased by CSS.
      find("summary", text: /\A#{I18n.t("securities.classification.title")}\z/i).click
    end
end
