require 'test_helper'
require 'securerandom'

class ZakatFoundationConstraintsTest < ActiveSupport::TestCase
  TABLES = %w[zakat_profiles zakat_asset_profiles zakat_ownerships zakat_rule_versions zakat_nisab_policies zakat_nisabs zakat_assessments zakat_assessment_items zakat_audit_events].freeze

  setup do
    @db = ActiveRecord::Base.connection
    raise 'Refusing to run against a non-test database' unless Rails.env.test? && @db.select_value('SELECT current_database()') == 'sure_test'
    @account = Account.where(family_id: User.select(:family_id)).first!
    @user = User.find_by!(family_id: @account.family_id)
    @family = @user.family_id
    @other_family = Family.where.not(id: @family).first!.id
  end

  test 'all nine foundation tables use UUID primary keys' do
    TABLES.each do |table|
      assert @db.table_exists?(table), "Missing #{table}"
      assert_equal 'id', @db.primary_key(table)
      assert_equal :uuid, @db.columns(table).find { |c| c.name == 'id' }.type
    end
  end

  test 'preferences are optional and no school or currency is inferred' do
    id = profile
    row = @db.select_one("SELECT madhhab, base_currency FROM zakat_profiles WHERE id = #{@db.quote(id)}")
    assert_nil row['madhhab']
    assert_nil row['base_currency']
  end

  test 'one profile per family and user' do
    profile
    rejects { profile }
  end

  test 'cross family profile is rejected by composite FK' do
    rejects { profile(family_id: @other_family) }
  end

  test 'invalid school and malformed currency are rejected' do
    rejects { profile(madhhab: 'invalid') }
    rejects { profile(base_currency: 'usd') }
  end

  test 'cross family ownership account is rejected' do
    id = profile
    other_account = Family.find(@other_family).accounts.create!(
      name: "Zakat isolation test account",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )

    assert_equal @other_family, other_account.family_id

    error = assert_raises(ActiveRecord::InvalidForeignKey) do
      ActiveRecord::Base.transaction(requires_new: true) do
        ownership(id, account_id: other_account.id)
      end
    end

    assert_equal "zo_account_fk",
      error.cause.result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
  end

  test 'confirmed zero ownership differs from unknown ownership' do
    id = profile
    zero = ownership(id, fraction: '0', evidence_status: 'confirmed', evidence_source: 'synthetic-test', confirmed_at: Time.current, effective_to: Date.new(2026, 2, 1))
    unknown = ownership(id, effective_from: Date.new(2026, 2, 1), evidence_status: 'unknown')
    assert_equal BigDecimal('0'), @db.select_value("SELECT fraction FROM zakat_ownerships WHERE id = #{@db.quote(zero)}")
    assert_nil @db.select_value("SELECT fraction FROM zakat_ownerships WHERE id = #{@db.quote(unknown)}")
  end

  test 'ownership fraction bounds precision and confirmation evidence' do
    id = profile
    ['-0.01', '1.01', '0.1234567890123', 'NaN', 'Infinity'].each do |value|
      rejects { ownership(id, fraction: value) }
    end
    rejects { ownership(id, evidence_status: 'confirmed', fraction: '0.5') }
    rejects { ownership(id, evidence_status: 'confirmed', attributed_amount: '10', amount_currency: 'USD', effective_to: Date.new(2026, 1, 2), evidence_source: 'synthetic-test', confirmed_at: Time.current) }
  end

  test 'ownership intervals cannot overlap and must have positive duration' do
    id = profile
    rejects { ownership(id, effective_to: Date.new(2026, 1, 1)) }
    ownership(id, effective_to: Date.new(2026, 3, 1))
    rejects { ownership(id, effective_from: Date.new(2026, 2, 1)) }
    assert ownership(id, effective_from: Date.new(2026, 3, 1))
  end

  test 'asset classification intervals cannot overlap' do
    id = profile
    attrs = { family_id: @family, profile_id: id, account_id: @account.id, kind: 'cash', evidence_status: 'draft' }
    insert('zakat_asset_profiles', attrs.merge(effective_from: Date.new(2026, 1, 1)))
    rejects { insert('zakat_asset_profiles', attrs.merge(effective_from: Date.new(2026, 2, 1))) }
  end

  test 'nisab requires a finite positive amount and verification timestamp' do
    _, policy = rule_and_policy
    attrs = { policy_id: policy, effective_from: Date.new(2026, 1, 1), currency: 'USD', unit: 'published_threshold', source_ref: 'synthetic-test', source_version: 'test-1', revision: 1, status: 'draft' }
    ['0', '-1', 'NaN', 'Infinity', '-Infinity'].each do |value|
      rejects { insert('zakat_nisabs', attrs.merge(amount: value)) }
    end
    rejects { insert('zakat_nisabs', attrs.merge(amount: '1000', status: 'verified')) }
    id = insert('zakat_nisabs', attrs.merge(amount: '1000.12345678901234567890123456789'))
    assert_equal BigDecimal('1000.12345678901234567890123456789'), @db.select_value("SELECT amount FROM zakat_nisabs WHERE id = #{@db.quote(id)}")
  end

  test 'incomplete assessment must not publish even a zero due amount' do
    id = profile
    rejects { assessment(id, due_amount: '0') }
    rejects { assessment(id, status: 'complete') }
    result = assessment(id)
    assert_nil @db.select_value("SELECT due_amount FROM zakat_assessments WHERE id = #{@db.quote(result)}")
  end

  test 'assessment input is idempotent and revision is unique' do
    id = profile
    assessment(id)
    rejects { assessment(id, revision: 2) }
    rejects { assessment(id, input_digest: 'b' * 64) }
    assert assessment(id, revision: 2, input_digest: 'b' * 64)
  end

  test 'assessment items reject invented unresolved amounts and invalid FX' do
    id = assessment(profile)
    attrs = { family_id: @family, assessment_id: id, asset_key: 'synthetic-asset', valuation_date: Date.new(2026, 1, 1), classification: 'unresolved', reason_code: 'missing_balance', evidence: '{}' }
    rejects { insert('zakat_assessment_items', attrs.merge(attributed_amount: '0')) }
    rejects { insert('zakat_assessment_items', attrs.merge(fx_rate: '0')) }
    rejects { insert('zakat_assessment_items', attrs.merge(fx_rate: '1')) }
    rejects { insert('zakat_assessment_items', attrs.merge(classification: 'included')) }
    assert insert('zakat_assessment_items', attrs)
    rejects { insert('zakat_assessment_items', attrs) }
  end

  test 'audit actor must belong to the same family' do
    attrs = { family_id: @other_family, actor_user_id: @user.id, event_type: 'access_denied', occurred_at: Time.current }
    rejects { insert('zakat_audit_events', attrs) }
    assert insert('zakat_audit_events', attrs.merge(family_id: @family))
  end

  private

  # Test-only helper. Every value is quoted by the adapter; table/column names
  # come exclusively from these static test cases, not HTTP inputs.
  def insert(table, attrs)
    attrs = { created_at: Time.current, updated_at: Time.current }.merge(attrs)
    columns = attrs.keys.map { |k| @db.quote_column_name(k) }.join(', ')
    values = attrs.values.map { |v| @db.quote(v) }.join(', ')
    @db.select_value("INSERT INTO #{@db.quote_table_name(table)} (#{columns}) VALUES (#{values}) RETURNING id")
  end

  def rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def profile(**attrs)
    insert('zakat_profiles', { family_id: @family, user_id: @user.id }.merge(attrs))
  end

  def ownership(id, **attrs)
    insert('zakat_ownerships', { family_id: @family, profile_id: id, account_id: @account.id, effective_from: Date.new(2026, 1, 1), evidence_status: 'draft' }.merge(attrs))
  end

  def assessment(id, **attrs)
    insert('zakat_assessments', { family_id: @family, profile_id: id, assessment_date: Date.new(2026, 1, 1), revision: 1, input_generation: 0, input_digest: 'a' * 64, status: 'incomplete', evidence: '{}', reason_codes: '["missing_balance"]' }.merge(attrs))
  end

  def rule_and_policy
    rule = insert('zakat_rule_versions', madhhab: 'hanafi', version: 'synthetic-test', artifact_digest: 'a' * 64, source_refs: '[]', effective_from: Date.new(2026, 1, 1), status: 'draft')
    policy = insert('zakat_nisab_policies', rule_version_id: rule, policy_key: 'synthetic-test', version: '1', basis: 'authority_published', source_key: 'synthetic-test', effective_from: Date.new(2026, 1, 1), date_policy: 'test-only', status: 'draft')
    [rule, policy]
  end
end
