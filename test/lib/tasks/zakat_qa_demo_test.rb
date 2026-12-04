require "test_helper"

RakeTaskTestHelper.load_task("zakat:qa_demo", "zakat")

# The QA demo must be repeatable, isolated from the original Sure demo and
# other families, and give the documented results on its fixed date.
class ZakatQaDemoTest < ActiveSupport::TestCase
  setup do
    @password = "qa-local-#{SecureRandom.hex(6)}"
  end

  test "creates its own families and users, and re-running duplicates nothing" do
    ZakatQaDemo.new(password: @password).run!
    counts = qa_counts

    ZakatQaDemo.new(password: @password).run!

    assert_equal counts, qa_counts
    assert_equal 2, Family.where("name LIKE ?", "#{ZakatQaDemo::QA_TAG}%").count
    assert_equal ZakatQaDemo::USERS.size, qa_user_ids.count
  end

  test "leaves every other family and user untouched" do
    others = Family.where.not("name LIKE ?", "#{ZakatQaDemo::QA_TAG}%")
    before = fingerprint(others)

    ZakatQaDemo.new(password: @password).run!

    assert_equal before, fingerprint(others)
    assert_equal 0, ZakatProfile.where.not(user_id: qa_user_ids).where("created_at > ?", 1.minute.ago).count
  end

  test "gives the documented results on the fixed date" do
    ZakatQaDemo.new(password: @password).run!

    main = result_for(:main)
    assert_equal :due, main.status
    assert_equal BigDecimal("250"), main.zakat_due       # 10,000 x 2.5%, gold nisab 8,500
    assert_equal BigDecimal("100"), main.paid_toward_due
    assert_equal BigDecimal("150"), main.outstanding

    assert_equal :below_nisab, result_for(:partner).status # 4,999.99 < 8,500

    debtor = result_for(:debtor)
    # 10,000 + 50% of 20,000 - 2,000 card = 18,000; Hanafi silver nisab 612.36
    assert_equal BigDecimal("18000"), debtor.zakatable_wealth
    assert_equal BigDecimal("450"), debtor.zakat_due

    sharer = result_for(:sharer)
    assert_equal BigDecimal("10000"), sharer.zakatable_wealth # 50% of 20,000
    assert_equal BigDecimal("250"), sharer.zakat_due
  end

  test "refuses to run in production" do
    RakeTaskTestHelper.prepare("zakat:qa_demo")
    Rails.env.stubs(:production?).returns(true)

    assert_raises(SystemExit) { capture_io { Rake::Task["zakat:qa_demo"].invoke } }
  end

  private
    def qa_user_ids
      # Emails are deterministically encrypted, so match them exactly, not with LIKE.
      User.where(email: ZakatQaDemo::USERS.values.pluck(:email)).select(:id)
    end

    def qa_counts
      families = Family.where("name LIKE ?", "#{ZakatQaDemo::QA_TAG}%")
      {
        accounts: Account.where(family: families).count,
        balances: Balance.joins(:account).where(accounts: { family_id: families.select(:id) }).count,
        entries: Entry.joins(:account).where(accounts: { family_id: families.select(:id) }).count,
        profiles: ZakatProfile.where(user_id: qa_user_ids).count,
        payments: ZakatPayment.where(user_id: qa_user_ids).count,
        harvests: ZakatHarvest.where(user_id: qa_user_ids).count,
        herds: ZakatLivestockHerd.where(user_id: qa_user_ids).count,
        prices: ZakatMetalPrice.where(family: families).count,
        settings: ZakatAccountSetting.where(user_id: qa_user_ids).count,
        shares: AccountShare.where(user_id: qa_user_ids).count
      }
    end

    def fingerprint(families)
      ids = families.select(:id)
      [
        families.order(:id).pluck(:id, :name, :currency, :updated_at),
        User.where(family_id: ids).order(:id).pluck(:id, :email, :password_digest, :preferences, :updated_at),
        Account.where(family_id: ids).order(:id).pluck(:id, :name, :balance, :updated_at),
        Entry.joins(:account).where(accounts: { family_id: ids }).count
      ]
    end

    def result_for(key)
      user = User.find_by!(email: ZakatQaDemo::USERS.fetch(key)[:email])
      profile = ZakatProfile.find_by!(user: user).to_profile
      Zakat::Calculator.new(Zakat::Dataset.new(user: user, as_of: ZakatQaDemo::AS_OF), profile: profile).result
    end
end
