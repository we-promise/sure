require "test_helper"

class Zakat::SnapshotTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @account_id = SecureRandom.uuid
  end

  def result(zakat_due:, cash:, nisab: 5584.5, madhab: :shafii)
    sample = Zakat::Result.sample(madhab: madhab, currency: "USD")
    line = sample.lines.first.with(account_id: @account_id, account_name: "Salary account",
                                   zakatable: Money.new(cash, "USD"))
    sample.with(zakat_due: Money.new(zakat_due, "USD"), lines: [ line ], deductions: [],
                nisab: sample.nisab.with(amount: Money.new(nisab, "USD")))
  end

  test "records only when the answer changes" do
    first = Zakat::Snapshot.record!(@user, result(zakat_due: 250, cash: 10_000))
    same = Zakat::Snapshot.record!(@user, result(zakat_due: 250, cash: 10_000))

    assert_equal first, same
    assert_equal 1, @user.zakat_snapshots.count

    Zakat::Snapshot.record!(@user, result(zakat_due: 300, cash: 12_000))
    assert_equal 2, @user.zakat_snapshots.count
  end

  test "explains which account and the nisab moved" do
    Zakat::Snapshot.record!(@user, result(zakat_due: 250, cash: 10_000, nisab: 5_000))
    Zakat::Snapshot.record!(@user, result(zakat_due: 300, cash: 12_000, nisab: 5_500))

    explanation = Zakat::Snapshot.latest_explanation_for(@user)

    assert_equal 250, explanation.from_due
    assert_equal 300, explanation.to_due
    assert_equal 50, explanation.delta
    assert_equal %i[nisab account], explanation.changes.map(&:kind)
    account_change = explanation.changes.last
    assert_equal "Salary account", account_change.label
    assert_equal 2_000, account_change.delta
  end

  test "no explanation before there are two snapshots" do
    assert_nil Zakat::Snapshot.latest_explanation_for(@user)
    Zakat::Snapshot.record!(@user, result(zakat_due: 250, cash: 10_000))
    assert_nil Zakat::Snapshot.latest_explanation_for(@user)
  end

  test "keeps only the latest snapshots" do
    stub_const = Zakat::Snapshot::KEEP
    (stub_const + 3).times { |i| Zakat::Snapshot.record!(@user, result(zakat_due: 100 + i, cash: 4_000 + i)) }

    assert_equal stub_const, @user.zakat_snapshots.count
  end

  test "snapshots belong to one user" do
    Zakat::Snapshot.record!(@user, result(zakat_due: 250, cash: 10_000))
    assert_equal 0, users(:family_member).zakat_snapshots.count
  end
end
