require "application_system_test_case"

class HoldingTagsTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)

    @holding = holdings(:one)
  end

  test "a tag picked in the drawer is saved and shown when it reopens" do
    visit account_path(@holding.account, tab: "holdings")
    open_tags_section

    find("[data-tag-select-target='button']").click
    find("[data-tag-select-target='option'][data-tag-id='#{tags(:one).id}']").click
    find("[data-tag-select-target='button']").click
    click_on I18n.t("securities.tags.save")

    assert_text I18n.t("securities.tags.saved")
    assert_current_path account_path(@holding.account, tab: "holdings")
    assert_equal [ tags(:one) ], @holding.security.tags_for(@user.family).to_a

    open_tags_section
    assert_selector "[data-tag-select-target='selectionContainer']", text: tags(:one).name
  end

  private
    def open_tags_section
      find("a[href='#{holding_path(@holding)}']", match: :first).click
      # The section heading is upper-cased by CSS.
      find("summary", text: /\A#{I18n.t("securities.tags.title")}\z/i).click
    end
end
