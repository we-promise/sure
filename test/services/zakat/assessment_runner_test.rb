require "test_helper"

class ZakatAssessmentRunnerTest < ActiveSupport::TestCase
  Runner = Zakat::AssessmentRunner

  setup do
    @user = users(:empty)
    Current.stubs(:user).returns(@user)
    Current.stubs(:true_user).returns(@user)
    Current.stubs(:family).returns(@user.family)
    @date = Date.new(2026, 6, 1)
    @profile = Runner::Profile.create!(family_id: @user.family_id, user_id: @user.id,
      madhhab: "shafii", country: "PS", base_currency: "ILS", preferred_policy_key: "test")
    account = @user.family.accounts.create!(owner: @user, accountable: Depository.new,
      name: "Test only", currency: "ILS", balance: 40_000)
    @user.stubs(:accessible_accounts).returns(Account.where(id: account.id))
    @balance = Balance.create!(account: account, date: @date, currency: "ILS", balance: 40_000,
      start_cash_balance: 40_000, flows_factor: 1)
    subject = { family_id: @user.family_id, profile_id: @profile.id, account_id: account.id,
      evidence_status: "confirmed", evidence_source: "TEST_ONLY", effective_from: @date - 400 }
    Runner::Asset.create!(**subject, kind: "bank_account")
    Runner::Ownership.create!(**subject, fraction: "1", confirmed_at: Time.current)
    @runner = Runner.new
  end

  test "unapproved rules cannot yield a payable amount and retries are idempotent" do
    row = @runner.call(date: @date)
    assert_equal "incomplete", row.status
    assert_includes row.reason_codes, "unapproved_rules"
    assert_nil row.due_amount
    assert_equal row.id, @runner.call(date: @date).id
    assert_equal 1, Runner::Event.where(profile_id: @profile.id).count
    assert_equal 40_000, Runner::Item.find_by!(assessment_id: row.id).attributed_amount
  end

  test "approved fixture reads exact balances and links revisions" do
    approve_fixture
    row = @runner.call(date: @date)
    assert_nil row.due_amount
    assert_includes row.reason_codes, "incomplete_daily_history"
    @balance.update!(start_cash_balance: 20_000, balance: 20_000)
    below = @runner.call(date: @date)
    assert_equal row.id, below.supersedes_id
    assert_equal 2, below.revision
    assert_equal "complete", below.status
    assert_equal 0, below.due_amount
    assert_equal 20_000, below.zakatable_total
    @balance.update!(start_cash_balance: 40_000, balance: 40_000)
    assert_equal 3, @runner.call(date: @date).revision
  end

  test "verified anniversary saves the full amount and evidence" do
    approve_fixture
    start = @date - 355
    months = [ [ 1446, 1, start ], [ 1446, 2, start + 30 ], [ 1447, 1, @date ], [ 1447, 2, @date + 30 ] ]
    records = months.map do |year, month, day|
      Zakat::OfficialHijriCalendar::MonthStart.new(country: "PS", year: year, month: month, date: day, source: "TEST_ONLY")
    end
    row = Runner.new(month_starts: records).call(date: @date) do |id, date, currency|
      assert_equal [ @profile.id, @date, "ILS" ], [ id, date, currency ]
      history = (start..date).map do |day|
        Zakat::HawlCalculator::Observation.new(date: day, wealth: 40_000, nisab: 30_600, acquisition: :none)
      end
      { history: history, history_starts_at_crossing: true }
    end
    assert_equal 1000, row.reload.due_amount
    assert_equal "completed", row.evidence["status"]
    assert_equal 356, row.evidence["history"].size
  end

  test "access revocation removes the account from the new snapshot" do
    @user.stubs(:accessible_accounts).returns(Account.none)
    row = @runner.call(date: @date)
    assert_includes row.reason_codes, "missing_accounts"
    assert_empty Runner::Item.where(assessment_id: row.id)
  end

  test "impersonation is denied before writing" do
    Current.stubs(:true_user).returns(nil)
    assert_raises(ActiveRecord::RecordNotFound) { @runner.call(date: @date) }
  end

  test "audit failure rolls back assessment and items" do
    Runner::Event.stubs(:create!).raises(ActiveRecord::RecordInvalid)
    assert_no_difference [ -> { Runner::Assessment.count }, -> { Runner::Item.count } ] do
      assert_raises(ActiveRecord::RecordInvalid) { @runner.call(date: @date) }
    end
  end

  private
    def approve_fixture
      approved = { status: "approved", reviewed_at: Time.current, effective_from: @date - 400 }
      rules = Zakat::Rules::Shafii
      version = Runner::Version.create!(**approved, madhhab: "shafii", version: rules::VERSION,
        source_refs: [ "TEST_ONLY" ], artifact_digest: rules.artifact_digest)
      policy = Runner::Policy.create!(**approved, rule_version_id: version.id, policy_key: "test", version: "1",
        country: "PS", basis: "authority_published", source_key: "TEST_ONLY", date_policy: "test")
      Runner::Nisab.create!(policy_id: policy.id, effective_from: @date - 400, revision: 1,
        amount: 30_600, currency: "ILS", unit: "published_threshold", status: "verified",
        verified_at: Time.current, source_ref: "TEST_ONLY", source_version: "1")
    end
end
