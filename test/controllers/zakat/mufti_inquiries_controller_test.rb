require "test_helper"

class Zakat::MuftiInquiriesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @asker = users(:family_admin)
    @mufti = users(:empty)
    Zakat::Mufti.create!(user: @mufti)
    @inquiry = @asker.zakat_inquiries.create!(question: "Is zakat due on an inherited shop share?")
    ensure_tailwind_build
  end

  test "is closed to users who are not muftis" do
    sign_in @asker

    get zakat_mufti_inquiries_url
    assert_redirected_to zakat_url

    patch zakat_mufti_inquiry_url(@inquiry), params: { zakat_inquiry: { answer: "No" } }
    assert_not @inquiry.reload.answered?
  end

  test "lists waiting questions without the asker's figures" do
    sign_in @mufti

    get zakat_mufti_inquiries_url

    assert_response :success
    assert_select "##{ActionView::RecordIdentifier.dom_id(@inquiry)}", text: /inherited shop share/
    assert_no_match @asker.email, response.body
  end

  test "answers a question" do
    sign_in @mufti

    patch zakat_mufti_inquiry_url(@inquiry), params: { zakat_inquiry: { answer: "Yes, at its market value." } }

    assert_redirected_to zakat_mufti_inquiries_url
    @inquiry.reload
    assert @inquiry.answered?
    assert_equal @mufti, @inquiry.answered_by
  end

  test "refuses an empty answer" do
    sign_in @mufti

    patch zakat_mufti_inquiry_url(@inquiry), params: { zakat_inquiry: { answer: " " } }

    assert_not @inquiry.reload.answered?
  end
end
