# frozen_string_literal: true

require "test_helper"

RakeTaskTestHelper.load_task("security:backfill_encryption", "security_backfill")

class SecurityBackfillTest < ActiveSupport::TestCase
  # Follows the suite convention (see test/encryption_verification_test.rb):
  # runs only when explicit encryption keys are configured, e.g.
  #
  #   ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=test \
  #   ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=test \
  #   ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=test \
  #   bin/rails test test/lib/tasks/security_backfill_test.rb
  setup do
    skip "Encryption not configured" unless User.encryption_ready?
    RakeTaskTestHelper.prepare("security:backfill_encryption")
  end

  # The task finds encrypted models at runtime. Compare that against the
  # `encrypts` lines in app/models, so a model the discovery misses fails here
  # instead of keeping plaintext that raises once the keys are live.
  test "backfill covers every encrypts declaration in app/models" do
    declared = Hash.new { |hash, key| hash[key] = [] }
    Dir[Rails.root.join("app/models/**/*.rb")].each do |path|
      File.read(path).scan(/^\s*encrypts\s+((?::\w+\s*,\s*)*:\w+)/) do |(names)|
        model = path.delete_prefix("#{Rails.root.join("app/models")}/").delete_suffix(".rb").camelize.constantize
        declared[model.base_class.table_name].concat(names.scan(/\w+/))
      end
    end
    assert_operator declared.size, :>=, 9, "the encrypts scan found too few models"

    output = run_backfill(dry_run: true)
    results = output["results"]
    discovered = encrypted_models_for_backfill.to_h { |model| [ model.table_name, model.encrypted_attributes.map(&:to_s) ] }

    declared.each do |table, fields|
      assert results.key?(table), "security:backfill_encryption does not cover #{table}"
      assert_empty fields - discovered[table], "#{table}: fields missing from the backfill"
    end
    tables = encrypted_models_for_backfill.map(&:table_name)
    assert_equal tables.uniq, tables, "two encrypted models share a table; their results would overwrite each other"

    # Framework models (ActionText::EncryptedRichText) declare `encrypts`
    # themselves; only models defined in this app must be ApplicationRecords.
    app_dir = Rails.root.join("app").to_s
    outside = ActiveRecord::Base.descendants.reject { |model| model <= ApplicationRecord || model.abstract_class? }
      .select { |model| model.encrypted_attributes.present? }
      .select { |model| Object.const_source_location(model.name.to_s)&.first.to_s.start_with?(app_dir) }
    assert_empty outside.map(&:name), "encrypted models outside ApplicationRecord are not backfilled"
  end

  # One plaintext row per encrypted model, as left by an install that ran
  # without keys. After one run, every encrypted column of every table must
  # hold ciphertext that decrypts to the original value.
  test "backfill encrypts plaintext in every encrypted column of every table" do
    connection = ActiveRecord::Base.connection
    rows = encrypted_models_for_backfill.to_h { |model| [ model, insert_plaintext_row(model) ] }

    output = run_backfill(dry_run: false)
    results = output["results"]

    rows.each do |model, (id, plaintext)|
      assert_equal 0, results.dig(model.table_name, "failed_count"), "#{model.table_name}: #{results[model.table_name]}"
      record = model.find(id)
      plaintext.each do |field, value|
        expected = json_column?(model, field) ? JSON.parse(value) : value
        assert_equal expected, record.public_send(field), "#{model.name}##{field} must decrypt to its original value"
        raw = connection.select_value(model.unscoped.where(id: id).select(field).to_sql).to_s
        refute_includes raw, "backfill-probe", "#{model.name}##{field} must be stored as ciphertext"
        assert ActiveRecord::Encryption.encryptor.encrypted?(raw),
          "#{model.name}##{field} must hold an encryption envelope"
      end
    end
  end

  test "backfill encrypts session user agents and hashes legacy IP addresses" do
    session = sessions(:one)
    ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql([
      "UPDATE sessions SET user_agent = ?, ip_address = ?, ip_address_digest = NULL WHERE id = ?",
      "Probe-Agent/1.0", "198.51.100.4", session.id ]))

    output = run_backfill(dry_run: false)
    results = output["results"]

    session.reload
    assert_equal "Probe-Agent/1.0", session.user_agent
    refute_includes session.read_attribute_before_type_cast(:user_agent).to_s, "Probe-Agent"
    assert_equal Digest::SHA256.hexdigest("198.51.100.4"), session.ip_address_digest
    assert_equal 0, results.dig("sessions", "failed_count")
    assert_equal 0, results.dig("session_ip_digests", "failed_count")
  end

  test "a clean non-dry-run completion marks the backfill flag complete" do
    Setting.encryption_backfill_completed_version = 0

    capture_io { Rake::Task["security:backfill_encryption"].invoke("500", "false") }

    assert_equal ActiveRecordEncryptionConfig::CURRENT_BACKFILL_VERSION, Setting.encryption_backfill_completed_version
  end

  test "a dry run does not mark the backfill flag complete" do
    Setting.encryption_backfill_completed_version = 0

    capture_io { Rake::Task["security:backfill_encryption"].invoke("500", "true") }

    assert_equal 0, Setting.encryption_backfill_completed_version
  end

  test "a clean run reports ok: true and exits zero" do
    out, _err, exit_status = invoke_backfill("500", "true")

    assert_nil exit_status, "a successful (or dry) run must not exit the process"
    assert_equal true, JSON.parse(out.lines.last)["ok"]
  end

  # An API key created before encryption was turned on has to keep working
  # once the backfill is done and the plaintext fallback is off. It still
  # authenticates, and revoking it reads display_key without raising.
  test "backfills a plaintext API key so it still authenticates and can be revoked" do
    api_key = api_keys(:active_key)
    ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql([
      "UPDATE api_keys SET display_key = ? WHERE id = ?", "legacy-plaintext-api-key", api_key.id ]))

    capture_io { Rake::Task["security:backfill_encryption"].invoke("500", "false") }

    refute_includes api_key.reload.read_attribute_before_type_cast(:display_key).to_s, "legacy-plaintext-api-key"

    without_plaintext_fallback do
      assert_equal api_key, ApiKey.find_by_value("legacy-plaintext-api-key")
      ApiKey.find(api_key.id).revoke!
    end
    assert api_key.reload.revoked?
  end

  # Pins the manifest's content to CURRENT_BACKFILL_VERSION: a manifest change
  # without a version bump would leave installs that completed the previous
  # backfill marked "complete", turning off the plaintext fallback for fields
  # their backfill never touched. On a deliberate change, bump the version and
  # add its digest here.
  BACKFILL_MANIFEST_DIGESTS = {
    4 => "9630168637fae661a583b828adb447e990416c8eae8b5f12eeaf1dad428acfb2",
    5 => "aef59eef15fde2bc5f8e12079235e86b586564755fa86f7459c7fd087c27ce71",
    6 => "8a7848cc0f0f829ebf0c9a54d349640696bb4e24f7f1e1e4b8bd5827e6f1fdd1",
    7 => "362ec2acfad421eaf6299bdeae78d859e13f8d4a65b6a3e615a80b274219698a",
    8 => "a4d113aa214e8754361484267d377174b2aeda3fe01c5ca0c553f9ab76ef2ab0",
    9 => "9f814939a5125a6903d9ba4e96392056ffafe9f6110b10b5c1cae0d87a564ac7",
    10 => "0bcaa72ed675acde5d5ae2ce72305bf73375c0faa5580fe80e3985e88aa4f9e4",
    11 => "e706a4aba7b25ef1ec3d9dacbd6ca489e4abe577b54875ac377a48138890b450",
    12 => "4122d5a8520c242fb5bad505511319806da13ed45996b47df2cb2ee34a4c041f",
    13 => "72593348d2ae17c23317f826de2e65b983356766c09fa3bcf92af01c26d54aa0",
    14 => "67408fc464b5bd8148f176b2e88628c0c190a2313158ec29a0e9011ee504150f"
  }.freeze

  test "backfill manifest changes come with a CURRENT_BACKFILL_VERSION bump" do
    digest = Digest::SHA256.hexdigest(ActiveRecordEncryptionConfig::BACKFILL_MANIFEST.sort.to_h.to_json)

    assert_equal BACKFILL_MANIFEST_DIGESTS[ActiveRecordEncryptionConfig::CURRENT_BACKFILL_VERSION], digest,
      "BACKFILL_MANIFEST changed - bump CURRENT_BACKFILL_VERSION and record the new digest (#{digest})"
  end

  # Regression test for a gap jjmata flagged: the previous test above only
  # checked that a `results` key exists for each of a hand-picked subset of
  # models, not that the *fields* backfilled for a model exactly match what
  # it actually `encrypts` - so a new encrypted field added to a model
  # without a matching manifest update would stay green here forever. This asserts exact parity for every model in the manifest.
  test "backfill manifest exactly matches each model's encrypted attributes" do
    ActiveRecordEncryptionConfig::BACKFILL_MANIFEST.each do |key, (model_class_name, fields)|
      model_class = model_class_name.constantize

      assert_equal fields.sort, model_class.encrypted_attributes.to_a.sort,
        "#{model_class_name} (results[:#{key}]) has drifted from " \
        "ActiveRecordEncryptionConfig::BACKFILL_MANIFEST - update the manifest " \
        "and bump CURRENT_BACKFILL_VERSION together with whatever changed " \
        "#{model_class_name}'s `encrypts` declarations"
    end
  end

  # The parity test above only checks models already listed in the manifest,
  # so a model that encrypts fields but was never added (Fio, Monobank and
  # Coinspot, previously) passed silently - and once the completed backfill
  # turns off the legacy-plaintext fallback, its old rows raise on read.
  # Session is excluded on purpose, see BACKFILL_MANIFEST's comment.
  test "every model with encrypted attributes is in the backfill manifest" do
    Rails.application.eager_load!

    manifest = ActiveRecordEncryptionConfig::BACKFILL_MANIFEST.values.to_h
    # Named, loadable classes only: anonymous test-only subclasses aren't real models.
    encrypted_models = ApplicationRecord.descendants.select do |model|
      !model.abstract_class? && model.name&.safe_constantize == model && model.encrypted_attributes.present?
    end

    encrypted_models.each do |model|
      next if model.base_class.name == "Session"

      fields = manifest[model.base_class.name]
      assert fields, "#{model.name} encrypts #{model.encrypted_attributes.to_a.sort.inspect} but is missing from " \
        "ActiveRecordEncryptionConfig::BACKFILL_MANIFEST - add it and bump CURRENT_BACKFILL_VERSION"
      assert_empty model.encrypted_attributes.to_a - fields,
        "#{model.name} encrypts fields the backfill manifest does not cover"
    end
  end

  # Rails encrypts deterministic attributes with the oldest configured scheme
  # while `previous` schemes exist. A rotation away from a compromised key
  # must still move them to the current key.
  test "backfill re-encrypts deterministic values under the current key during a rotation" do
    old_key_provider = ActiveRecord::Encryption::DeterministicKeyProvider.new(SecureRandom.hex(32))
    probe_class = Class.new(ApplicationRecord) do
      self.table_name = "invite_codes"
      def self.name = "InviteCodeRotationProbe"
      encrypts :token, deterministic: true, previous: [ { deterministic: true, key_provider: old_key_provider } ]
    end
    current_key_provider = probe_class.type_for_attribute(:token).key_provider
    encryptor = ActiveRecord::Encryption.encryptor

    record = probe_class.create!(token: "rotation-probe-token")
    old_ciphertext = record.read_attribute_before_type_cast(:token)
    assert_equal "rotation-probe-token", encryptor.decrypt(old_ciphertext, key_provider: old_key_provider)
    assert_raises(ActiveRecord::Encryption::Errors::Decryption) do
      encryptor.decrypt(old_ciphertext, key_provider: current_key_provider)
    end

    backfill_model(probe_class.where(id: record.id), %i[token], 500, false)

    new_ciphertext = probe_class.connection.select_value(
      probe_class.where(id: record.id).select(:token).to_sql)
    assert_equal "rotation-probe-token", encryptor.decrypt(new_ciphertext, key_provider: current_key_provider)
    assert_raises(ActiveRecord::Encryption::Errors::Decryption) do
      encryptor.decrypt(new_ciphertext, key_provider: old_key_provider)
    end
  end

  private

    # Reads as an install does after a completed backfill, when
    # support_unencrypted_data is off.
    def without_plaintext_fallback
      previous = ActiveRecord::Encryption.config.support_unencrypted_data
      ActiveRecord::Encryption.config.support_unencrypted_data = false
      yield
    ensure
      ActiveRecord::Encryption.config.support_unencrypted_data = previous
    end

    def encrypted_models_for_backfill
      ActiveRecordEncryptionConfig::BACKFILL_MANIFEST.values.map { |name, _| name.constantize } + [ Session ]
    end

    # Runs the task like an operator would and returns its JSON report. The
    # task exits 1 when rows fail, which must not end the test process.
    def run_backfill(dry_run:)
      task = Rake::Task["security:backfill_encryption"]
      task.reenable
      output, = capture_io do
        task.invoke("500", dry_run.to_s)
      rescue SystemExit
        nil
      end
      JSON.parse(output.lines.last)
    end

    def json_column?(model, field)
      %i[json jsonb].include?(model.columns_hash[field.to_s].type)
    end

    # Writes plaintext into every encrypted column with raw SQL: into a
    # fixture row where the table has one (so its check constraints hold),
    # otherwise into a new row with placeholder values.
    def insert_plaintext_row(model)
      plaintext = model.encrypted_attributes.to_h do |field|
        value = json_column?(model, field) ? { "probe" => "backfill-probe-#{field}" }.to_json : "backfill-probe-#{field}"
        [ field.to_s, value ]
      end

      id = model.unscoped.order(:id).pick(:id)
      if id
        model.unscoped.where(id: id).update_all(plaintext.keys.map { |field| "#{model.connection.quote_column_name(field)} = ?" }
          .join(", ").then { |sql| [ sql, *plaintext.values ] })
      else
        id = insert_row(model.table_name, plaintext, fresh_parents: true)
      end
      [ id, plaintext ]
    end

    # fresh_parents: a new parent row per foreign key, so unique indexes that
    # span the parent (one account per item and kind, ...) are not hit.
    def insert_row(table, given = {}, fresh_parents: false)
      connection = ActiveRecord::Base.connection
      references = connection.foreign_keys(table).to_h { |fk| [ fk.column, fk.to_table ] }

      values = connection.columns(table).each_with_object({}) do |column, map|
        next if given.key?(column.name) || column.null || !column.default.nil? || column.default_function
        map[column.name] =
          if references.key?(column.name)
            fresh_parents ? insert_row(references[column.name]) : existing_or_new_row(references[column.name])
          else
            placeholder_for(table, column)
          end
      end.merge(given)

      columns = values.keys.map { |name| connection.quote_column_name(name) }.join(", ")
      quoted = values.values.map { |value| connection.quote(value) }.join(", ")
      connection.select_value("INSERT INTO #{connection.quote_table_name(table)} (#{columns}) VALUES (#{quoted}) RETURNING id")
    end

    def existing_or_new_row(table)
      ActiveRecord::Base.connection.select_value("SELECT id FROM #{ActiveRecord::Base.connection.quote_table_name(table)} LIMIT 1") ||
        insert_row(table)
    end

    def placeholder_for(table, column)
      # A check constraint that limits the column to a list of values
      # ("kind::text = ANY (ARRAY['wallet'::...])") names a valid one.
      allowed = ActiveRecord::Base.connection.check_constraints(table).lazy.filter_map do |constraint|
        constraint.expression[/\b#{column.name}::[\w ]+= (?:ANY \(ARRAY\[)?'([^']*)'/, 1]
      end.first
      return allowed if allowed

      case column.type
      when :uuid then SecureRandom.uuid
      when :integer, :bigint, :decimal, :float then 0
      when :boolean then false
      when :date then Date.current
      when :datetime, :timestamp then Time.current
      when :json, :jsonb then "{}"
      when :enum then ActiveRecord::Base.connection.select_value("SELECT unnest(enum_range(NULL::#{column.sql_type})) LIMIT 1")
      else column.array? ? "{}" : "backfill-placeholder-#{SecureRandom.hex(4)}"
      end
    end

    # The task now calls `exit 1` on a failed (non-dry-run) invocation.
    # capture_io's own `return` never runs if the block it wraps raises past
    # it, so plain `capture_io { ... invoke ... }` would make out/err
    # unreachable for a failing run - rescue inside the block instead, so
    # stdout is still captured and the exit status is still observable.
    def invoke_backfill(*args)
      exit_status = nil
      out, err = capture_io do
        begin
          Rake::Task["security:backfill_encryption"].invoke(*args)
        rescue SystemExit => e
          exit_status = e.status
        end
      end
      [ out, err, exit_status ]
    end
end
