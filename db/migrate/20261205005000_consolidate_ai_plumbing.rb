# For databases upgrading from before the AI plumbing release.
# AI plumbing is one atomic upgrade. Keep data conversions in dependency order,
# and reverse that order on rollback. Nested steps retain their own helper/model scope.
class ConsolidateAiPlumbing < ActiveRecord::Migration[8.1]
  class AddAccountToFamilyDocuments < ActiveRecord::Migration[8.1]
    # Who may read a document is decided by its account, so the account moves out of `metadata`
    # into a column that can be joined and indexed. Nullable: a tax return or a contract has none.
    def up
      # Deleting the account clears a document's account rather than blocking the deletion. A
      # statement's document keeps its statement link in metadata, so FamilyDocument.readable_by's
      # statement-role check still applies to it.
      add_reference :family_documents, :account, type: :uuid, null: true, index: true,
                    foreign_key: { on_delete: :nullify }

      # Backfill from metadata. The id is matched as text against the strict UUID form, so a
      # malformed value matches nothing instead of failing a `::uuid` cast, and only within the
      # document's own family.
      execute <<~SQL
        UPDATE family_documents
        SET account_id = accounts.id
        FROM accounts
        WHERE family_documents.metadata->>'account_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          AND accounts.id::text = lower(family_documents.metadata->>'account_id')
          AND accounts.family_id = family_documents.family_id
      SQL
    end

    def down
      remove_reference :family_documents, :account, foreign_key: true
    end
  end

  # Prompt overrides become one per feature: the provider
  # no longer decides which override a family's categorization or merchant detection reads.
  #
  #   categorizer_openai, categorizer_anthropic -> categorize_transactions
  #   merchant_openai,    merchant_anthropic    -> detect_merchants
  #
  # Where a family has both and they differ, the one for the provider this install calls is kept:
  # LLM_PROVIDER or the saved setting, unless that provider has no key and the other has, as
  # Provider::Registry.preferred_llm_provider falls back. The other goes to a DebugLogEntry that
  # the prompts page shows until the family admin next saves.
  class CollapseAiPromptOverrideKeys < ActiveRecord::Migration[8.1]
    PAIRS = {
      "categorize_transactions" => %w[categorizer_openai categorizer_anthropic],
      "detect_merchants" => %w[merchant_openai merchant_anthropic]
    }.freeze
    DROPPED_CATEGORY = "ai_prompt_override_dropped".freeze

    class Family < ActiveRecord::Base
      self.table_name = "families"
    end

    def up
      anthropic = provider_in_use == "anthropic"

      Family.where("ai_prompt_overrides ?| array[:keys]", keys: PAIRS.values.flatten).find_each do |family|
        overrides = family.ai_prompt_overrides.to_h.dup

        PAIRS.each do |key, (openai_key, anthropic_key)|
          openai, claude = overrides.delete(openai_key).presence, overrides.delete(anthropic_key).presence
          next if openai.nil? && claude.nil?

          kept, other = anthropic ? [ claude || openai, (openai if claude) ] : [ openai || claude, (claude if openai) ]
          overrides[key] = kept
          record_dropped(family, key, other) if other && other != kept
        end

        family.update_columns(ai_prompt_overrides: overrides)
      end
    end

    def down
      Family.where("ai_prompt_overrides ?| array[:keys]", keys: PAIRS.keys).find_each do |family|
        overrides = family.ai_prompt_overrides.to_h.dup
        PAIRS.each do |key, old_keys|
          text = overrides.delete(key)
          old_keys.each { overrides[_1] = text } if text
        end
        family.update_columns(ai_prompt_overrides: overrides)
      end
    end

    private
      def provider_in_use
        order = llm_provider == "anthropic" ? %w[anthropic openai] : %w[openai anthropic]
        order.find { key?(_1) } || order.first
      end

      def key?(provider)
        if provider == "anthropic"
          ENV["ANTHROPIC_ACCESS_TOKEN"].present? || ENV["ANTHROPIC_API_KEY"].present? || setting?("anthropic_access_token")
        else
          openai_token = ENV["OPENAI_ACCESS_TOKEN"].present? || setting?("openai_access_token")
          # A custom URL without a model builds no OpenAI route (LegacyEnvConfig#openai).
          url = ENV["OPENAI_URI_BASE"].presence || setting_value("openai_uri_base")
          custom_url = url.present? && !native_openai?(url)
          openai_token && (!custom_url || ENV["OPENAI_MODEL"].present? || setting?("openai_model"))
        end
      end

      def setting?(var) = setting_value(var).present?

      # Decoded as the settings library stores it (YAML), so a saved " " is blank, as at runtime.
      def setting_value(var)
        value = select_value(ActiveRecord::Base.sanitize_sql([ "SELECT value FROM settings WHERE var = ?", var ]))
        YAML.safe_load(value.to_s).to_s.presence
      rescue Psych::Exception
        nil
      end

      # OpenAI's own API, regional hosts included (us.api.openai.com), as Provider::Openai.hosted_endpoint?
      # decided when this migration was written; it builds a route without OPENAI_MODEL (#4836).
      def native_openai?(url)
        uri = URI.parse(url.to_s)
        uri.scheme == "https" && uri.host.to_s.downcase.match?(/\A(?:[a-z0-9-]+\.)?api\.openai\.com\z/) &&
          uri.port == 443 && uri.path.to_s.sub(%r{/+\z}, "").in?([ "", "/v1" ])
      rescue URI::InvalidURIError
        false
      end

      # As Setting.llm_provider: LLM_PROVIDER wins over the saved value.
      def llm_provider = ENV["LLM_PROVIDER"].presence || setting_value("llm_provider") || "openai"

      def record_dropped(family, key, text)
        execute ActiveRecord::Base.sanitize_sql([
          "INSERT INTO debug_log_entries (id, category, level, message, source, family_id, metadata, created_at, updated_at) " \
          "VALUES (gen_random_uuid(), ?, 'warn', ?, ?, ?, ?::jsonb, now(), now())",
          DROPPED_CATEGORY, "A prompt override was dropped when the per-provider overrides merged", self.class.name,
          family.id, { key:, text: }.to_json
        ])
      end
  end

  # The Jev choice moves from the family to the instance: one setting, which the deprecated AI ENV
  # path reads. An instance with one family keeps that family's choice; on any other, every family
  # goes back to the LLM, and an instance admin who picks Jev picks it for every family.
  class MoveCategorizationProviderToSetting < ActiveRecord::Migration[8.1]
    CONSTRAINT = "chk_families_categorization_provider".freeze

    def up
      choices = select_values("SELECT categorization_provider FROM families")
      if choices == [ "jev" ] && setting.nil?
        execute "INSERT INTO settings (var, value, created_at, updated_at) VALUES ('categorization_provider', '--- jev\n', now(), now())"
        clear_settings_cache
      end

      remove_check_constraint :families, name: CONSTRAINT
      remove_column :families, :categorization_provider
    end

    def down
      add_column :families, :categorization_provider, :string, default: "llm", null: false
      add_check_constraint :families, "categorization_provider::text = ANY (ARRAY['llm'::character varying::text, 'jev'::character varying::text])",
                           name: CONSTRAINT

      execute "UPDATE families SET categorization_provider = 'jev'" if setting == "jev" && select_value("SELECT count(*) FROM families").to_i == 1
      # The setting starts with this migration, so no row predates it: the choice is the family's again.
      execute "DELETE FROM settings WHERE var = 'categorization_provider'"
      clear_settings_cache
    end

    private
      def setting
        select_value("SELECT value FROM settings WHERE var = 'categorization_provider'")&.delete_prefix("--- ")&.strip.presence
      end

      # rails-settings-cached keeps every setting in one cache entry, which a raw insert doesn't
      # touch. Cleared after commit: a process that read the settings before then would cache the
      # map without the new row again.
      def clear_settings_cache
        ActiveRecord.after_all_transactions_commit do
          Setting.clear_cache
        rescue StandardError
          nil
        end
      end
  end

  # Shadow comparisons for any feature: `ai_comparisons` replaces
  # `categorization_comparisons`. Each old row is copied as a `categorize` comparison: the
  # providers become the routes' endpoints, the category names become the family's category ids
  # where one has that name, and the names and Jev's probabilities stay in `metadata`.
  class MoveCategorizationComparisonsToAiComparisons < ActiveRecord::Migration[8.1]
    def up
      create_table :ai_comparisons, id: :uuid do |t|
        t.string :feature, null: false
        t.references :family, type: :uuid, null: false, foreign_key: true, index: false
        t.string :subject_type
        t.uuid :subject_id
        t.jsonb :primary_route, null: false, default: {}
        t.jsonb :shadow_route, null: false, default: {}
        t.string :primary_value
        t.string :shadow_value
        t.decimal :primary_confidence, precision: 5, scale: 4
        t.decimal :shadow_confidence, precision: 5, scale: 4
        t.boolean :agreed, null: false
        t.jsonb :metadata, null: false, default: {}
        t.timestamps
      end
      add_index :ai_comparisons, %i[family_id feature agreed created_at], name: "index_ai_comparisons_on_family_feature_agreement"
      add_index :ai_comparisons, %i[subject_type subject_id]

      execute <<~SQL
        INSERT INTO ai_comparisons (id, feature, family_id, subject_type, subject_id, primary_route, shadow_route,
                                    primary_value, shadow_value, shadow_confidence, agreed, metadata, created_at, updated_at)
        SELECT c.id, 'categorize', c.family_id, CASE WHEN c.transaction_id IS NULL THEN NULL ELSE 'Transaction' END, c.transaction_id,
               jsonb_build_object('endpoint', c.applied_provider), jsonb_build_object('endpoint', c.shadow_provider),
               (SELECT cat.id::text FROM categories cat WHERE cat.family_id = c.family_id AND cat.name = c.applied_category_name ORDER BY cat.created_at LIMIT 1),
               (SELECT cat.id::text FROM categories cat WHERE cat.family_id = c.family_id AND cat.name = c.shadow_category_name ORDER BY cat.created_at LIMIT 1),
               c.shadow_confidence, c.agreed,
               jsonb_strip_nulls(jsonb_build_object(
                 'primary_category_name', c.applied_category_name, 'shadow_category_name', c.shadow_category_name,
                 'shadow_probabilities', NULLIF(c.shadow_probabilities, '{}'::jsonb))),
               c.created_at, c.updated_at
        FROM categorization_comparisons c
      SQL

      drop_table :categorization_comparisons
    end

    def down
      create_table :categorization_comparisons, id: :uuid do |t|
        t.boolean :agreed, null: false
        t.string :applied_category_name
        t.string :applied_provider, null: false
        t.uuid :family_id, null: false
        t.string :shadow_category_name
        t.decimal :shadow_confidence, precision: 5, scale: 4
        t.jsonb :shadow_probabilities, default: {}, null: false
        t.string :shadow_provider, null: false
        t.uuid :transaction_id
        t.timestamps
      end
      add_index :categorization_comparisons, %i[family_id agreed created_at], name: "index_categorization_comparisons_on_family_agreement"
      add_index :categorization_comparisons, :transaction_id
      add_foreign_key :categorization_comparisons, :families
      add_foreign_key :categorization_comparisons, :transactions, on_delete: :nullify

      execute <<~SQL
        INSERT INTO categorization_comparisons (id, agreed, applied_category_name, applied_provider, family_id, shadow_category_name,
                                                shadow_confidence, shadow_probabilities, shadow_provider, transaction_id, created_at, updated_at)
        SELECT a.id, a.agreed,
               COALESCE(a.metadata->>'primary_category_name', (SELECT name FROM categories WHERE id::text = a.primary_value)),
               COALESCE(a.primary_route->>'endpoint', 'unknown'), a.family_id,
               COALESCE(a.metadata->>'shadow_category_name', (SELECT name FROM categories WHERE id::text = a.shadow_value)),
               a.shadow_confidence, COALESCE(a.metadata->'shadow_probabilities', '{}'::jsonb),
               COALESCE(a.shadow_route->>'endpoint', 'unknown'),
               (SELECT t.id FROM transactions t WHERE t.id = a.subject_id), a.created_at, a.updated_at
        FROM ai_comparisons a
        WHERE a.feature = 'categorize'
      SQL

      drop_table :ai_comparisons
    end
  end

  # How each PDF import was read: the "Read as" the user asked for, the way that was used
  # and the model that read it, and the extraction's checks. Auto starts from the last way that
  # passed for the same account and model.
  class AddPdfReadingToImports < ActiveRecord::Migration[8.1]
    def change
      add_column :imports, :read_as, :string
      add_column :imports, :read_with, :string
      add_column :imports, :read_model, :string
      add_column :imports, :extraction_checks, :jsonb
      add_index :imports, %i[account_id read_model updated_at], where: "type = 'PdfImport' AND read_with IS NOT NULL",
                                                                name: "index_pdf_imports_on_account_and_read_model"
    end
  end

  # How many of a rule run's transactions still wait for an AI answer. One AI job now carries every
  # transaction and re-queues itself per batch, so pending_jobs_count no longer counts down;
  # this does, per batch.
  class AddTransactionsAwaitingAiToRuleRuns < ActiveRecord::Migration[8.1]
    def change
      add_column :rule_runs, :transactions_awaiting_ai, :integer, null: false, default: 0
    end
  end

  class AddFinishReasonToLlmUsages < ActiveRecord::Migration[8.1]
    def change
      # The answering request of a call carries why the model stopped
      # (RubyLLM's finish reason). Written by Ai::Instrumentation::UsageSubscriber
      # from the call's `.ai` event; failed requests have none.
      add_column :llm_usages, :finish_reason, :string
    end
  end

  # A reread claim is specific to one job attempt, so a delayed job cannot clear a
  # later reading or a publish. Tool drafts remember their source PDF so two
  # extracts of one statement cannot leave overlapping live drafts.
  class AddRereadClaimToImports < ActiveRecord::Migration[8.1]
    def change
      add_column :imports, :reread_token, :string
      add_column :imports, :source_pdf_import_id, :uuid
    end
  end

  # One statement can back more than one import, so an entry needs to say which
  # import's reading marked it: discarding that reading releases only its marks.
  class AddReconciliationOwnerToEntries < ActiveRecord::Migration[8.1]
    def change
      add_column :entries, :reconciled_by_import_id, :uuid
    end
  end

  # An OpenAI vector store lives on the server that created it. Recording that server's URL lets
  # deletion and index polls reach the store after the configured endpoint changes, instead of
  # sending its id to another server.
  class AddVectorStoreEndpointToFamilies < ActiveRecord::Migration[8.1]
    def change
      add_column :families, :vector_store_endpoint, :string
    end
  end

  class AddJobTransactionsModifiedToRuleRuns < ActiveRecord::Migration[8.1]
    def change
      add_column :rule_runs, :job_transactions_modified, :integer, default: 0, null: false

      # On a run this finds still waiting on its AI jobs, transactions_modified
      # holds only what those jobs have reported, so up copies it to
      # job_transactions_modified.
      reversible do |dir|
        dir.up do
          execute <<~SQL.squish
            UPDATE rule_runs SET job_transactions_modified = transactions_modified
            WHERE pending_jobs_count > 0
          SQL
        end
      end
    end
  end

  # The ids an Ai::GenerationJob chain works through, one row per item, so each job carries a run id
  # and a cursor and reads only its own window instead of passing every remaining id along (#5077).
  class CreateAiGenerationRuns < ActiveRecord::Migration[8.1]
    def change
      create_table :ai_generation_runs, id: :uuid do |t|
        t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
        t.string :feature, null: false
        t.integer :item_count, null: false

        t.timestamps
      end
      add_index :ai_generation_runs, :updated_at

      # No foreign key on item_id: it names a transaction or a merchant, depending on the feature.
      create_table :ai_generation_run_items, primary_key: [ :run_id, :position ] do |t|
        t.uuid :run_id, null: false
        t.integer :position, null: false
        t.uuid :item_id, null: false
      end
      add_foreign_key :ai_generation_run_items, :ai_generation_runs, column: :run_id, on_delete: :cascade
    end
  end

  # The prompt overrides the key collapse set aside move from debug_log_entries to
  # families.ai_prompt_overrides["dropped"] ({ key => text }), so the text's only copy no longer
  # depends on the debug log being kept. A family with two entries for one key keeps the newest.
  class MoveDroppedAiPromptOverridesToFamilies < ActiveRecord::Migration[8.1]
    CATEGORY = "ai_prompt_override_dropped".freeze
    DROPPED_KEY = "dropped".freeze

    def up
      rows = select_all(sanitize([ "SELECT family_id, metadata FROM debug_log_entries WHERE category = ? AND family_id IS NOT NULL ORDER BY created_at", CATEGORY ]))
      rows.group_by { _1["family_id"] }.each do |family_id, entries|
        dropped = entries.to_h { |entry| metadata = json(entry["metadata"]); [ metadata["key"], metadata["text"] ] }.compact_blank
        next if dropped.empty?

        execute sanitize([ <<~SQL, dropped.to_json, family_id ])
          UPDATE families
          SET ai_prompt_overrides = jsonb_set(COALESCE(ai_prompt_overrides, '{}'::jsonb), '{#{DROPPED_KEY}}',
                                              COALESCE(ai_prompt_overrides -> '#{DROPPED_KEY}', '{}'::jsonb) || ?::jsonb)
          WHERE id = ?
        SQL
      end
      execute sanitize([ "DELETE FROM debug_log_entries WHERE category = ?", CATEGORY ])
    end

    def down
      rows = select_all("SELECT id, ai_prompt_overrides -> '#{DROPPED_KEY}' AS dropped FROM families WHERE ai_prompt_overrides ? '#{DROPPED_KEY}'")
      rows.each do |row|
        json(row["dropped"]).each do |key, text|
          execute sanitize([
            "INSERT INTO debug_log_entries (id, category, level, message, source, family_id, metadata, created_at, updated_at) " \
            "VALUES (gen_random_uuid(), ?, 'warn', ?, ?, ?, ?::jsonb, now(), now())",
            CATEGORY, "A prompt override was dropped when the per-provider overrides merged", "CollapseAiPromptOverrideKeys",
            row["id"], { key:, text: }.to_json
          ])
        end
        execute sanitize([ "UPDATE families SET ai_prompt_overrides = ai_prompt_overrides - ? WHERE id = ?", DROPPED_KEY, row["id"] ])
      end
    end

    private
      def sanitize(statement) = ActiveRecord::Base.sanitize_sql(statement)

      def json(value) = value.is_a?(String) ? JSON.parse(value) : value.to_h
  end

  # Each Ai::GenerationJob claims its step of the run as it applies its batch, so a replayed job, or a
  # second copy of one, can't report the same batch to a RuleRun twice (#5077). next_job holds the
  # arguments the last committed step queues next, for a replay of a job that ended before queuing it.
  class AddStepToAiGenerationRuns < ActiveRecord::Migration[8.1]
    def change
      add_column :ai_generation_runs, :step, :integer, null: false, default: 0
      add_column :ai_generation_runs, :next_job, :jsonb
    end
  end

  # Main (#5701) linked processed PDFs to their statements in an account_statement_id column. The AI
  # plumbing keeps that link in metadata and filters on the document's account
  # (FamilyDocument.readable_by), so each link moves there, with its statement's account, and the
  # column goes. Processed PDFs left unlinked stay hidden from everyone (readable_by): each family
  # with any gets one DebugLogEntry naming them, so support can say why an excerpt is missing.
  class MoveFamilyDocumentStatementLinksIntoMetadata < ActiveRecord::Migration[8.1]
    # FamilyDocument::UNKNOWN_STATEMENT, copied so the migration doesn't change with the model.
    UNKNOWN_STATEMENT = <<~SQL.squish.freeze
      family_documents.account_id IS NULL
      AND jsonb_exists(COALESCE(family_documents.metadata, '{}'::jsonb), 'type')
      AND NOT jsonb_exists_any(COALESCE(family_documents.metadata, '{}'::jsonb), array['account_statement_id', 'pdf_import_id'])
    SQL

    def up
      execute <<~SQL.squish
        UPDATE family_documents
        SET metadata = COALESCE(family_documents.metadata, '{}'::jsonb) || jsonb_build_object('account_statement_id', statements.id::text),
            account_id = statements.account_id
        FROM account_statements AS statements
        WHERE statements.id = family_documents.account_statement_id
          AND family_documents.metadata->>'account_statement_id' IS NULL
      SQL

      # A rollback removes account_id but retains statement metadata. Restore ownership
      # from that authoritative link on reapply without overwriting existing metadata.
      execute <<~SQL.squish
        UPDATE family_documents
        SET account_id = statements.account_id
        FROM account_statements AS statements
        WHERE statements.id::text = family_documents.metadata->>'account_statement_id'
          AND statements.family_id = family_documents.family_id
      SQL

      remove_reference :family_documents, :account_statement, type: :uuid, index: true,
                       foreign_key: { on_delete: :cascade }

      log_hidden_documents
    end

    def down
      add_reference :family_documents, :account_statement, type: :uuid, index: true,
                    foreign_key: { on_delete: :cascade }

      # Main's document search hides a processed PDF without this link. A statement deleted since
      # leaves the column empty.
      execute <<~SQL.squish
        UPDATE family_documents
        SET account_statement_id = statements.id
        FROM account_statements AS statements
        WHERE statements.id::text = family_documents.metadata->>'account_statement_id'
      SQL
    end

    private
      def log_hidden_documents
        hidden = execute(<<~SQL.squish).cmd_tuples
          INSERT INTO debug_log_entries (family_id, category, level, message, source, metadata, created_at, updated_at)
          SELECT family_id, 'documents', 'warn',
                 'Processed PDFs are hidden from document search: which statement each came from is unknown',
                 '#{self.class.name}',
                 jsonb_build_object('count', COUNT(*), 'family_document_ids', jsonb_agg(id ORDER BY created_at),
                                    'filenames', jsonb_agg(filename ORDER BY created_at)),
                 now(), now()
          FROM family_documents
          WHERE #{UNKNOWN_STATEMENT}
          GROUP BY family_id
        SQL
        say "#{hidden} famil#{hidden == 1 ? "y has" : "ies have"} processed PDFs hidden from document search (DebugLogEntry, category documents)" if hidden.positive?
      end
  end

  # One row per smart-fill or smart-configure request. The row is what the browser
  # watches and what Stop addresses; the answer is stored so a reload of the
  # dialog still shows it (and the Turbo Stream can carry only a frame with a src).
  class CreateRecurringTransactionSuggestions < ActiveRecord::Migration[8.1]
    def change
      create_table :recurring_transaction_suggestions, id: :uuid do |t|
        t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
        t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
        # Smart-fill starts from an entry, before a bill exists; smart-configure
        # from a series. Exactly one of the two identifies the suggestion's subject.
        t.references :recurring_transaction, type: :uuid, foreign_key: { on_delete: :cascade }
        t.references :entry, type: :uuid, foreign_key: { on_delete: :cascade }
        t.boolean :income, default: false, null: false
        t.string :mode, null: false
        t.string :status, default: "pending", null: false
        t.jsonb :result
        t.string :error
        t.timestamps
      end

      add_check_constraint :recurring_transaction_suggestions,
                           "(recurring_transaction_id IS NOT NULL) <> (entry_id IS NOT NULL)",
                           name: "recurring_transaction_suggestions_one_subject"
      add_index :recurring_transaction_suggestions, [ :family_id, :created_at ]

      # Two clicks can race the lookup-and-insert in both controllers. Serialising
      # on the subject row covers ordinary requests; these partial indexes keep
      # another writer from creating a second pending job even outside them.
      add_index :recurring_transaction_suggestions, [ :family_id, :user_id, :entry_id, :income ],
                unique: true, where: "status = 'pending' AND mode = 'fill'", name: "idx_recurring_suggestions_pending_fill"
      add_index :recurring_transaction_suggestions, [ :family_id, :user_id, :recurring_transaction_id ],
                unique: true, where: "status = 'pending' AND mode = 'configure'", name: "idx_recurring_suggestions_pending_configure"
    end
  end

  # One derived import per source import: an AI tool that finishes after its
  # request gave up must not create a second import when the client retries.
  # `source_pdf_import_id` already marks tool drafts but has no index, and older
  # rows can contain duplicates, so the durable link gets its own indexed column.
  class AddSourceImportIdToImports < ActiveRecord::Migration[8.1]
    def change
      add_reference :imports, :source_import, type: :uuid, foreign_key: { to_table: :imports, on_delete: :nullify }, index: false
      add_index :imports, :source_import_id, unique: true, where: "source_import_id IS NOT NULL",
                                             name: "idx_imports_source_import_unique"
    end
  end

  # Who uploaded a document or a statement. Its search copy is sent only while that person may use
  # `embed` with their own AI switch on, and the indexing job checks again before sending.
  class AddUploaderToDocumentsAndStatements < ActiveRecord::Migration[8.1]
    def change
      add_reference :family_documents, :uploader, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
      add_reference :account_statements, :uploader, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
    end
  end

  # What an importing claim is for: "read" (a PDF's AI reading) or "publish". Stop may end a
  # reading, never a publish that is committing rows.
  class AddClaimToImports < ActiveRecord::Migration[8.1]
    def change
      add_column :imports, :claim, :string
    end
  end

  STEPS = [
    AddAccountToFamilyDocuments,
    CollapseAiPromptOverrideKeys,
    MoveCategorizationProviderToSetting,
    MoveCategorizationComparisonsToAiComparisons,
    AddPdfReadingToImports,
    AddTransactionsAwaitingAiToRuleRuns,
    AddFinishReasonToLlmUsages,
    AddRereadClaimToImports,
    AddReconciliationOwnerToEntries,
    AddVectorStoreEndpointToFamilies,
    AddJobTransactionsModifiedToRuleRuns,
    CreateAiGenerationRuns,
    MoveDroppedAiPromptOverridesToFamilies,
    AddStepToAiGenerationRuns,
    MoveFamilyDocumentStatementLinksIntoMetadata,
    CreateRecurringTransactionSuggestions,
    AddSourceImportIdToImports,
    AddUploaderToDocumentsAndStatements,
    AddClaimToImports
  ].freeze

  def up
    STEPS.each { |step| step.new.migrate(:up) }
  end

  def down
    STEPS.reverse_each { |step| step.new.migrate(:down) }
  end
end
