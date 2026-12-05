require "test_helper"

class FitrPersonTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "accepts each relationship" do
    FitrPerson::RELATIONSHIPS.each do |relationship|
      assert FitrPerson.new(user: @user, name: "Amina", relationship: relationship).valid?, relationship
    end
  end

  test "rejects an unknown relationship" do
    person = FitrPerson.new(user: @user, name: "Amina", relationship: "cousin")

    assert person.invalid?
    assert person.errors[:relationship].any?
  end

  test "requires a name" do
    person = FitrPerson.new(user: @user, name: "  ", relationship: "self")

    assert person.invalid?
    assert person.errors.added?(:name, :blank)
  end

  test "active by default" do
    person = FitrPerson.create!(user: @user, name: "Amina", relationship: "self")

    assert person.active?
    assert_includes @user.fitr_people.active, person
  end
end
