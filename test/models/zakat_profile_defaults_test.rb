require "test_helper"

# Existing users get Contemporary without it counting as their choice; an
# explicit choice is never overwritten; running the backfill twice is safe.
class ZakatProfileDefaultsTest < ActiveSupport::TestCase
  test "backfill gives users without a profile the Contemporary default" do
    ZakatProfile.delete_all

    ZakatProfile.backfill_existing_users!

    assert_equal User.count, ZakatProfile.count
    assert ZakatProfile.all.all? { |p| p.madhab == "contemporary" && p.madhab_source == "existing_user_default" }
    assert ZakatProfile.all.none?(&:explicit_choice?)
  end

  test "backfill keeps an explicit choice and is idempotent" do
    ZakatProfile.delete_all
    user = users(:family_admin)
    ZakatProfile.create!(user: user, madhab: "hanbali", madhab_source: "explicit", overrides: { "jewelry" => "zakatable" })

    ZakatProfile.backfill_existing_users!
    ZakatProfile.backfill_existing_users!

    assert_equal User.count, ZakatProfile.count
    kept = ZakatProfile.find_by!(user: user)
    assert_equal "hanbali", kept.madhab
    assert_equal({ "jewelry" => "zakatable" }, kept.overrides)
    assert kept.explicit_choice?
  end

  test "a user has at most one profile, enforced by the database" do
    user = users(:family_admin)
    ZakatProfile.where(user: user).delete_all
    ZakatProfile.create!(user: user, madhab: "maliki")

    assert_raises(ActiveRecord::RecordNotUnique) do
      ZakatProfile.new(user: user, madhab: "shafii").save!(validate: false)
    end
  end

  test "unknown madhab and source values are rejected" do
    user = users(:family_admin)

    assert_not ZakatProfile.new(user: user, madhab: "unknown").valid?
    assert_not ZakatProfile.new(user: user, madhab: "hanafi", madhab_source: "guessed").valid?
    assert_raises(ActiveRecord::StatementInvalid) do
      ZakatProfile.new(user: user, madhab: "hanafi", madhab_source: "guessed").save!(validate: false)
    end
  end

  test "existing profiles in a family stay separate per user" do
    admin = users(:family_admin)
    member = admin.family.users.where.not(id: admin.id).first
    ZakatProfile.where(user: [ admin, member ]).delete_all
    ZakatProfile.create!(user: admin, madhab: "hanafi")
    ZakatProfile.create!(user: member, madhab: "shafii")

    assert_equal %w[hanafi shafii], [ admin, member ].map { |u| ZakatProfile.find_by(user: u).madhab }
  end
end
