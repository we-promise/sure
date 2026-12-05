# Who uploaded a document or a statement. Its search copy is sent only while that person may use
# `embed` with their own AI switch on, and the indexing job checks again before sending.
class AddUploaderToDocumentsAndStatements < ActiveRecord::Migration[8.1]
  def change
    add_reference :family_documents, :uploader, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
    add_reference :account_statements, :uploader, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
  end
end
