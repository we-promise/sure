# Makes a stored statement's search copy (AccountStatement#index_in_vector_store!), on `embed`'s
# lane. The upload has already succeeded, so a failure here is logged for support, never raised.
class IndexAccountStatementJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:embed) }

  # The second argument, an uploader's id, is carried by jobs queued by earlier releases and unused.
  def perform(statement_id, _legacy_uploader_id = nil)
    statement = AccountStatement.find_by(id: statement_id)
    return unless statement&.family&.embedding_allowed?

    return if statement.index_in_vector_store!
    return if statement.indexed_in_vector_store?
    # Only a configured store refusing the upload is worth recording.
    return unless statement.original_file.attached? && VectorStore.configured?

    DebugLogEntry.capture(
      category: "documents",
      level: "warn",
      message: "Vector store provider refused the account statement upload",
      source: "IndexAccountStatementJob",
      family: statement.family,
      metadata: { account_statement_id: statement_id }
    )
  rescue StandardError => e
    statement&.family&.note_indexing_failure(e)
    DebugLogEntry.capture(
      category: "documents",
      level: "warn",
      message: "Vector store indexing failed for account statement: #{e.class}: #{e.message}",
      source: "IndexAccountStatementJob",
      family: statement&.family,
      metadata: { account_statement_id: statement_id }
    )
  end
end
