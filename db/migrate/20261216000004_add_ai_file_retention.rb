# What a household keeps once its files are indexed: uploaded documents' files (dropped today, so
# off) and statement files (kept today, so on), when the household stopped keeping statement files
# (those from before then stay), and when a statement's file was dropped.
class AddAiFileRetention < ActiveRecord::Migration[8.1]
  def change
    add_column :families, :ai_keep_document_files, :boolean, default: false, null: false
    add_column :families, :ai_keep_statement_files, :boolean, default: true, null: false
    add_column :families, :ai_statement_files_dropped_since, :datetime
    add_column :account_statements, :original_file_purged_at, :datetime
  end
end
