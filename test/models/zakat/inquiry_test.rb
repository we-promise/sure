require "test_helper"

class Zakat::InquiryTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @mufti = users(:empty)
  end

  test "needs a question of at least five characters" do
    assert_not @user.zakat_inquiries.new(question: "hi").valid?
    assert @user.zakat_inquiries.new(question: "Is zakat due on a shop share?").valid?
  end

  test "records who answered and when" do
    inquiry = @user.zakat_inquiries.create!(question: "Is zakat due on a shop share?")
    assert_includes Zakat::Inquiry.pending, inquiry

    inquiry.answer!("Yes, at its market value each year.", by: @mufti)

    assert inquiry.answered?
    assert_equal @mufti, inquiry.answered_by
    assert_includes Zakat::Inquiry.answered, inquiry
  end
end
