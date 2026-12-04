# PostgreSQL foundation for the R08 design. No financial data is backfilled.
class CreateZakatFoundations < ActiveRecord::Migration[8.1]
  TABLES = %i[zakat_profiles zakat_asset_profiles zakat_ownerships zakat_rule_versions zakat_nisab_policies zakat_nisabs zakat_assessments zakat_assessment_items zakat_audit_events].freeze
  SCHOOLS = "'hanafi','shafii','maliki','hanbali'".freeze

  def up
    # Required for UUID equality in dated exclusion constraints. Retained on rollback
    # because another feature may use the extension.
    enable_extension 'btree_gist' unless extension_enabled?('btree_gist')
    add_index :users, [:family_id, :id], unique: true, name: 'idx_zakat_users_family_id'
    add_index :accounts, [:family_id, :id], unique: true, name: 'idx_zakat_accounts_family_id'

    table(:zakat_profiles) do |t|
      t.uuid :family_id, null: false
      t.uuid :user_id, null: false
      t.string :madhhab
      t.string :base_currency
      t.string :country
      t.string :preferred_policy_key
      t.bigint :input_generation, default: 0, null: false
      t.integer :lock_version, default: 0, null: false
    end
    unique :zakat_profiles, [:family_id, :id], 'zp_family_id'
    unique :zakat_profiles, [:family_id, :user_id], 'zp_subject'
    add_foreign_key :zakat_profiles, :families
    tenant_fk :zakat_profiles, :users, :user_id, 'zp_user_fk'
    ck :zakat_profiles, "madhhab IN (#{SCHOOLS})", 'zp_school'
    code :zakat_profiles, :base_currency, 3, 'zp_currency'
    code :zakat_profiles, :country, 2, 'zp_country'
    ck :zakat_profiles, 'input_generation >= 0 AND lock_version >= 0', 'zp_generation'

    table(:zakat_asset_profiles) do |t|
      subject(t)
      t.uuid :account_id, null: false
      interval(t)
      t.string :kind, null: false
      t.string :subtype
      t.string :purpose
      t.jsonb :details, default: {}, null: false
      t.string :evidence_status, null: false
      t.string :evidence_source
    end
    asset_keys :zakat_asset_profiles, 'zap'
    ck :zakat_asset_profiles, "length(btrim(kind)) > 0 AND jsonb_typeof(details) = 'object'", 'zap_details'
    ck :zakat_asset_profiles, "evidence_status IN ('draft','confirmed','disputed','unknown') AND (evidence_status <> 'confirmed' OR nullif(btrim(evidence_source),'') IS NOT NULL)", 'zap_evidence'

    table(:zakat_ownerships) do |t|
      subject(t)
      t.uuid :account_id, null: false
      interval(t)
      t.decimal :fraction
      t.decimal :attributed_amount
      t.string :amount_currency
      t.string :evidence_status, null: false
      t.string :evidence_source
      t.datetime :confirmed_at
      t.integer :lock_version, default: 0, null: false
    end
    asset_keys :zakat_ownerships, 'zo'
    ck :zakat_ownerships, 'fraction BETWEEN 0 AND 1 AND scale(fraction) <= 12', 'zo_fraction'
    finite :zakat_ownerships, :attributed_amount, 'zo_amount', nonnegative: true
    code :zakat_ownerships, :amount_currency, 3, 'zo_currency'
    ck :zakat_ownerships, '(attributed_amount IS NULL) = (amount_currency IS NULL) AND (fraction IS NULL OR attributed_amount IS NULL) AND (attributed_amount IS NULL OR (effective_to IS NOT NULL AND effective_to = effective_from + 1))', 'zo_amount_shape'
    # Amount-only evidence is not yet confirmed: R10 must define reconciliation.
    ck :zakat_ownerships, "evidence_status IN ('draft','confirmed','disputed','unknown') AND (evidence_status <> 'confirmed' OR (fraction IS NOT NULL AND confirmed_at IS NOT NULL AND nullif(btrim(evidence_source),'') IS NOT NULL))", 'zo_evidence'
    ck :zakat_ownerships, 'lock_version >= 0', 'zo_lock'

    table(:zakat_rule_versions) do |t|
      t.string :madhhab, null: false
      t.string :version, null: false
      t.string :artifact_digest, null: false
      t.jsonb :source_refs, null: false
      interval(t)
      t.datetime :reviewed_at
      t.string :status, null: false
    end
    unique :zakat_rule_versions, [:madhhab, :version], 'zrv_version'
    ck :zakat_rule_versions, "madhhab IN (#{SCHOOLS}) AND length(btrim(version)) > 0 AND artifact_digest ~ '^[0-9a-f]{64}$'", 'zrv_identity'
    ck :zakat_rule_versions, "jsonb_typeof(source_refs) = 'array' AND status IN ('draft','approved','retired') AND (status <> 'approved' OR (reviewed_at IS NOT NULL AND source_refs <> '[]'::jsonb))", 'zrv_review'
    interval_check :zakat_rule_versions, 'zrv_interval'

    table(:zakat_nisab_policies) do |t|
      t.uuid :rule_version_id, null: false
      t.string :policy_key, null: false
      t.string :version, null: false
      t.string :basis, null: false
      t.string :country
      t.string :source_key, null: false
      interval(t)
      t.decimal :fine_weight_grams
      t.string :fixing
      t.string :date_policy, null: false
      t.datetime :reviewed_at
      t.string :status, null: false
    end
    add_foreign_key :zakat_nisab_policies, :zakat_rule_versions, column: :rule_version_id
    unique :zakat_nisab_policies, [:rule_version_id, :policy_key, :version], 'znp_version'
    add_index :zakat_nisab_policies, [:policy_key, :effective_from], name: 'znp_date'
    code :zakat_nisab_policies, :country, 2, 'znp_country'
    finite :zakat_nisab_policies, :fine_weight_grams, 'znp_weight', positive: true
    ck :zakat_nisab_policies, "basis IN ('gold','silver','authority_published') AND (basis = 'authority_published' OR (fine_weight_grams IS NOT NULL AND nullif(btrim(fixing),'') IS NOT NULL))", 'znp_basis'
    ck :zakat_nisab_policies, "status IN ('draft','approved','retired') AND (status <> 'approved' OR reviewed_at IS NOT NULL)", 'znp_review'
    interval_check :zakat_nisab_policies, 'znp_interval'

    table(:zakat_nisabs) do |t|
      t.uuid :policy_id, null: false
      interval(t)
      t.date :observed_on
      t.datetime :published_at
      t.datetime :verified_at
      t.string :currency, null: false
      t.decimal :amount, null: false
      t.string :unit, null: false
      t.string :source_ref, null: false
      t.string :source_version, null: false
      t.integer :revision, null: false
      t.uuid :supersedes_id
      t.string :status, null: false
    end
    add_foreign_key :zakat_nisabs, :zakat_nisab_policies, column: :policy_id
    unique :zakat_nisabs, [:policy_id, :effective_from, :revision], 'zn_revision'
    unique :zakat_nisabs, [:policy_id, :effective_from, :id], 'zn_subject_id'
    add_foreign_key :zakat_nisabs, :zakat_nisabs, column: [:policy_id, :effective_from, :supersedes_id], primary_key: [:policy_id, :effective_from, :id], name: 'zn_previous_fk'
    ck :zakat_nisabs, 'revision >= 1 AND (supersedes_id IS NULL OR supersedes_id <> id)', 'zn_revision_valid'
    finite :zakat_nisabs, :amount, 'zn_amount', positive: true
    code :zakat_nisabs, :currency, 3, 'zn_currency'
    ck :zakat_nisabs, "status IN ('draft','verified','rejected') AND (status <> 'verified' OR verified_at IS NOT NULL) AND length(btrim(source_ref)) > 0 AND length(btrim(source_version)) > 0 AND length(btrim(unit)) > 0", 'zn_provenance'
    interval_check :zakat_nisabs, 'zn_interval'

    table(:zakat_assessments) do |t|
      subject(t)
      t.date :assessment_date, null: false
      t.integer :revision, null: false
      t.bigint :input_generation, null: false
      t.string :input_digest, null: false
      t.uuid :rule_version_id
      t.uuid :nisab_id
      t.string :base_currency
      t.string :status, null: false
      %i[nisab_amount zakatable_total due_unrounded due_amount].each { |name| t.decimal name }
      t.jsonb :evidence, null: false
      t.jsonb :reason_codes, null: false
      t.uuid :supersedes_id
    end
    tenant_fk :zakat_assessments, :zakat_profiles, :profile_id, 'za_profile_fk'
    add_foreign_key :zakat_assessments, :zakat_rule_versions, column: :rule_version_id
    add_foreign_key :zakat_assessments, :zakat_nisabs, column: :nisab_id
    unique :zakat_assessments, [:family_id, :id], 'za_family_id'
    unique :zakat_assessments, [:profile_id, :assessment_date, :revision], 'za_revision'
    unique :zakat_assessments, [:profile_id, :assessment_date, :input_generation, :input_digest], 'za_input'
    unique :zakat_assessments, [:family_id, :profile_id, :assessment_date, :id], 'za_subject_id'
    add_foreign_key :zakat_assessments, :zakat_assessments, column: [:family_id, :profile_id, :assessment_date, :supersedes_id], primary_key: [:family_id, :profile_id, :assessment_date, :id], name: 'za_previous_fk'
    add_index :zakat_assessments, [:profile_id, :input_generation], name: 'za_generation'
    code :zakat_assessments, :base_currency, 3, 'za_currency'
    finite :zakat_assessments, :nisab_amount, 'za_nisab', positive: true
    %i[zakatable_total due_unrounded due_amount].each { |n| finite :zakat_assessments, n, "za_#{n}", nonnegative: true }
    ck :zakat_assessments, "revision >= 1 AND input_generation >= 0 AND input_digest ~ '^[0-9a-f]{64}$' AND (supersedes_id IS NULL OR supersedes_id <> id)", 'za_revision_valid'
    ck :zakat_assessments, "jsonb_typeof(evidence) = 'object' AND jsonb_typeof(reason_codes) = 'array'", 'za_json'
    ck :zakat_assessments, "status IN ('complete','incomplete','unsupported','failed') AND ((status = 'complete' AND rule_version_id IS NOT NULL AND nisab_id IS NOT NULL AND base_currency IS NOT NULL AND nisab_amount IS NOT NULL AND zakatable_total IS NOT NULL AND due_unrounded IS NOT NULL AND due_amount IS NOT NULL AND reason_codes = '[]'::jsonb AND evidence <> '{}'::jsonb) OR (status <> 'complete' AND due_unrounded IS NULL AND due_amount IS NULL AND reason_codes <> '[]'::jsonb))", 'za_complete'

    table(:zakat_assessment_items) do |t|
      t.uuid :family_id, null: false
      t.uuid :assessment_id, null: false
      t.string :asset_key, null: false
      t.uuid :account_id
      t.date :valuation_date, null: false
      t.string :classification, null: false
      t.string :reason_code, null: false
      t.decimal :source_balance
      t.string :source_currency
      t.decimal :fx_rate
      t.date :fx_date
      t.string :fx_source
      t.decimal :ownership_fraction
      t.decimal :attributed_amount
      t.jsonb :evidence, null: false
    end
    tenant_fk :zakat_assessment_items, :zakat_assessments, :assessment_id, 'zai_assessment_fk'
    tenant_fk :zakat_assessment_items, :accounts, :account_id, 'zai_account_fk'
    unique :zakat_assessment_items, [:assessment_id, :asset_key], 'zai_asset'
    add_index :zakat_assessment_items, [:account_id, :valuation_date], name: 'zai_account_date'
    code :zakat_assessment_items, :source_currency, 3, 'zai_currency'
    finite :zakat_assessment_items, :source_balance, 'zai_balance'
    finite :zakat_assessment_items, :attributed_amount, 'zai_amount'
    finite :zakat_assessment_items, :fx_rate, 'zai_fx', positive: true
    ck :zakat_assessment_items, 'ownership_fraction BETWEEN 0 AND 1 AND scale(ownership_fraction) <= 12', 'zai_fraction'
    ck :zakat_assessment_items, "(fx_rate IS NULL OR (fx_date IS NOT NULL AND nullif(btrim(fx_source),'') IS NOT NULL)) AND (source_balance IS NULL OR source_currency IS NOT NULL)", 'zai_provenance'
    ck :zakat_assessment_items, "classification IN ('included','excluded','unresolved') AND (classification <> 'included' OR attributed_amount IS NOT NULL) AND (classification <> 'unresolved' OR attributed_amount IS NULL) AND length(btrim(reason_code)) > 0 AND jsonb_typeof(evidence) = 'object'", 'zai_classification'

    table(:zakat_audit_events) do |t|
      t.uuid :family_id, null: false
      t.uuid :profile_id
      t.uuid :actor_user_id
      t.string :event_type, null: false
      t.datetime :occurred_at, null: false
      t.string :request_id
      t.jsonb :metadata, null: false, default: {}
    end
    add_foreign_key :zakat_audit_events, :families
    tenant_fk :zakat_audit_events, :zakat_profiles, :profile_id, 'zae_profile_fk'
    tenant_fk :zakat_audit_events, :users, :actor_user_id, 'zae_actor_fk'
    add_index :zakat_audit_events, [:family_id, :occurred_at], name: 'zae_family_date'
    add_index :zakat_audit_events, [:profile_id, :occurred_at], name: 'zae_profile_date'
    ck :zakat_audit_events, "event_type IN ('preference_changed','ownership_changed','assessment_created','assessment_invalidated','access_denied','rule_changed','source_approved','asset_changed') AND jsonb_typeof(metadata) = 'object'", 'zae_event'
  end

  def down
    TABLES.reverse_each { |name| drop_table name }
    remove_index :accounts, name: 'idx_zakat_accounts_family_id'
    remove_index :users, name: 'idx_zakat_users_family_id'
  end

  private

  def table(name, &block)
    create_table(name, id: :uuid, default: -> { 'gen_random_uuid()' }) do |t|
      block.call(t)
      t.timestamps null: false
    end
  end

  def subject(t)
    t.uuid :family_id, null: false
    t.uuid :profile_id, null: false
  end

  def interval(t)
    t.date :effective_from, null: false
    t.date :effective_to
  end

  def interval_check(table, name)
    ck table, 'effective_to IS NULL OR effective_to > effective_from', name
  end

  def unique(table, cols, name)
    add_index table, cols, unique: true, name: name
  end

  def ck(table, expression, name)
    add_check_constraint table, expression, name: name
  end

  def code(table, col, length, name)
    ck table, "#{col} ~ '^[A-Z]{#{length}}$'", name
  end

  def finite(table, col, name, positive: false, nonnegative: false)
    expr = "#{col} > '-Infinity'::numeric AND #{col} < 'Infinity'::numeric"
    expr += " AND #{col} > 0" if positive
    expr += " AND #{col} >= 0" if nonnegative
    ck table, expr, name
  end

  def tenant_fk(from, to, column, name)
    add_foreign_key from, to, column: [:family_id, column], primary_key: [:family_id, :id], name: name
  end

  def asset_keys(table, prefix)
    tenant_fk table, :zakat_profiles, :profile_id, "#{prefix}_profile_fk"
    tenant_fk table, :accounts, :account_id, "#{prefix}_account_fk"
    unique table, [:family_id, :account_id, :profile_id, :effective_from], "#{prefix}_date"
    add_index table, [:profile_id, :effective_from], name: "#{prefix}_profile_date"
    interval_check table, "#{prefix}_interval"
    add_exclusion_constraint table, "family_id WITH =, account_id WITH =, profile_id WITH =, daterange(effective_from, effective_to, '[)') WITH &&", using: :gist, name: "#{prefix}_no_overlap"
  end
end
