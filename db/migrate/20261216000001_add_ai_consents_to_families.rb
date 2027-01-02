class AddAiConsentsToFamilies < ActiveRecord::Migration[8.1]
  # What each consent key sent at this release (Ai::Routes.sends_for), kept here so the migration
  # doesn't change when the routing table does. A later release that sends more asks again.
  SENDS = {
    "chat" => %w[chat_messages looked_up_financial_data stored_document_text],
    "bill_setup" => %w[transaction_dates transaction_amounts transaction_names category_names bill_configuration],
    "extract_pdf" => %w[uploaded_document],
    "embed" => %w[depends_on_vector_store search_query],
    "categorize" => %w[transaction_names transaction_notes transaction_amounts transaction_types merchant_names category_names],
    "detect_merchants" => %w[transaction_names transaction_notes transaction_amounts transaction_types merchant_names],
    "shadow_categorize" => %w[transaction_names transaction_notes transaction_amounts transaction_types merchant_names category_names]
  }.freeze

  # Which families get each key: what runs for them today, nothing more. Background features ran
  # while an active admin had AI on; a member's features while that member had it on.
  STAND_IN = "EXISTS (SELECT 1 FROM users u WHERE u.family_id = families.id AND u.role IN ('admin', 'super_admin') " \
             "AND u.active AND u.ai_enabled)".freeze
  ANY_MEMBER = "EXISTS (SELECT 1 FROM users u WHERE u.family_id = families.id AND u.ai_enabled)".freeze
  CONDITIONS = {
    "categorize" => STAND_IN,
    "detect_merchants" => STAND_IN,
    "shadow_categorize" => "#{STAND_IN} AND families.categorization_shadow_rate > 0",
    "chat" => "#{ANY_MEMBER} AND families.assistant_type <> 'mcp_only'",
    "bill_setup" => ANY_MEMBER,
    "extract_pdf" => ANY_MEMBER,
    "embed" => ANY_MEMBER
  }.freeze

  def up
    add_column :families, :ai_consents, :jsonb, null: false, default: {}
    save_env_assistant_type
    grant_what_runs_today
    execute "UPDATE families SET assistant_type = 'builtin' WHERE assistant_type NOT IN ('builtin', 'external')"
    add_check_constraint :families, "assistant_type IN ('builtin', 'external')", name: "chk_families_assistant_type"
  end

  def down
    remove_check_constraint :families, name: "chk_families_assistant_type"
    remove_column :families, :ai_consents
  end

  private
    # ASSISTANT_TYPE overrode every family's own type, and nothing reads it after this release.
    def save_env_assistant_type
      type = ENV["ASSISTANT_TYPE"]
      execute "UPDATE families SET assistant_type = #{connection.quote(type)}" if type.in?(%w[builtin external mcp_only])
    end

    # `by` is null: the upgrade agreed, not a person.
    def grant_what_runs_today
      at = Time.current.utc.iso8601
      CONDITIONS.each do |key, condition|
        entry = { key => { "sends" => SENDS.fetch(key), "at" => at, "by" => nil } }
        execute <<~SQL.squish
          UPDATE families SET ai_consents = ai_consents || #{connection.quote(entry.to_json)}::jsonb
          WHERE #{condition}
        SQL
      end
    end
end
