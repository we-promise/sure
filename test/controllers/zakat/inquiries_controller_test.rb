require "test_helper"

class Zakat::InquiriesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    ensure_tailwind_build
  end

  test "requires sign in" do
    get zakat_inquiries_url
    assert_redirected_to new_session_url
  end

  test "sends a question for the signed-in user" do
    sign_in @admin

    assert_difference -> { @admin.zakat_inquiries.count }, 1 do
      post zakat_inquiries_url, params: { zakat_inquiry: { question: "Is zakat due on an inherited shop share?", user_id: @member.id } }
    end

    assert_redirected_to zakat_inquiries_url
    assert_equal 0, @member.zakat_inquiries.count
  end

  test "prefills the form from the question page" do
    sign_in @admin

    get zakat_inquiries_url(q: "zakat on camels")

    assert_response :success
    assert_select "textarea[name='zakat_inquiry[question]']", text: "zakat on camels"
  end

  test "shows only the user's own questions, with the answer" do
    mine = @admin.zakat_inquiries.create!(question: "My own question here")
    mine.answer!("The answer to it", by: users(:empty))
    @member.zakat_inquiries.create!(question: "Someone else's question")
    sign_in @admin

    get zakat_inquiries_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(mine)}", text: /The answer to it/
    assert_no_match "Someone else's question", response.body
  end
end
