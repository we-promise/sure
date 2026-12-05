require "test_helper"

# The demo households must give the numbers the documentation promises.
class Zakat::ScenariosTest < ActiveSupport::TestCase
  setup do
    @rows = Zakat::Scenarios.create_all!
  end

  # Emails are encrypted, so look each login up instead of using LIKE.
  def scenario_users
    (1..6).filter_map { |n| User.find_by(email: "scenario#{n}@zakat.local") }
  end

  def result(number, madhab)
    User.find_by!(email: "scenario#{number}@zakat.local").zakat_result(madhab: madhab)
  end

  test "creates six households with their own login" do
    assert_equal 6, @rows.size
    assert_equal 6, scenario_users.size
  end

  test "scenario 1: a dip below nisab is ignored by Hanafi and restarts the Shafi'i year" do
    assert_equal BigDecimal("1250"), result(1, "hanafi").zakat_due.amount
    assert_equal :hawl_running, result(1, "shafii").status
  end

  test "scenario 3: growing wealth is 1,500 for Hanafi and 1,000 plus 500 early for Shafi'i" do
    assert_equal BigDecimal("1500"), result(3, "hanafi").zakat_due.amount
    shafii = result(3, "shafii")
    assert_equal BigDecimal("1000"), shafii.zakat_due.amount
    assert_equal BigDecimal("500"), shafii.zakat_advance.amount
  end

  test "scenario 5: a card debt removes Hanafi zakat but not Shafi'i" do
    assert_equal :below_nisab, result(5, "hanafi").status
    assert_equal BigDecimal("1250"), result(5, "shafii").zakat_due.amount
  end

  test "running it again rebuilds instead of duplicating" do
    first_ids = scenario_users.map(&:id)
    Zakat::Scenarios.create_all!

    assert_equal 6, scenario_users.size
    assert_empty first_ids & scenario_users.map(&:id)
  end

  test "creates one demo mufti who can open the question queue, even when run twice" do
    Zakat::Scenarios.create_mufti!
    mufti = Zakat::Scenarios.create_mufti!

    assert mufti.zakat_mufti?
    assert_equal 1, Zakat::Mufti.where(user: mufti).count
    assert_equal mufti, User.find_by(email: Zakat::Scenarios::MUFTI_EMAIL)
  end
end
