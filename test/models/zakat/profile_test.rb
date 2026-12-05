require "test_helper"

class Zakat::ProfileTest < ActiveSupport::TestCase
  test "another family member cannot validate a profile under their effective identity" do
    Current.set(session: Session.new(user: users(:family_member))) do
      profile = Zakat::Profile.new(user: users(:family_admin), reporting_currency: "USD")
      assert_predicate profile, :invalid?
      assert_includes profile.errors.attribute_names, :user
    end
  end
end
