# llm_usages.operation holds an AI feature's key (Ai::Routes::MATRIX). Rows from before the routing
# table hold the older providers' names, which would split each feature's history in two. A name
# that isn't listed stays as it is.
class RenameLlmUsageOperationsToFeatureKeys < ActiveRecord::Migration[8.1]
  FEATURE_KEYS = {
    "auto_categorize" => "categorize",
    "auto_detect_merchants" => "detect_merchants",
    "enhance_provider_merchants" => "enhance_merchants",
    "process_pdf" => "extract_pdf",
    "process_pdf_vision" => "extract_pdf",
    "extract_bank_statement" => "extract_pdf",
    "suggest_bill_setup" => "bill_setup"
  }.freeze

  def up
    cases = FEATURE_KEYS.map { |old, key| "WHEN #{quote(old)} THEN #{quote(key)}" }.join(" ")
    execute <<~SQL
      UPDATE llm_usages SET operation = CASE operation #{cases} END
      WHERE operation IN (#{FEATURE_KEYS.keys.map { quote(_1) }.join(", ")})
    SQL
  end

  # Several old names became one key, so which one a row had is gone. The older code reads any name.
  def down
  end
end
