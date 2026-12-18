# Queues a search copy for each of a family's stored statements that has none, after its Documents
# row is turned on. Each copy is made by IndexAccountStatementJob, which checks for an existing one
# under the statement's row lock, so a PDF import indexing the same file can't make a second.
class IndexStoredStatementsJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:embed) }

  def perform(family)
    return unless family.embedding_allowed?

    family.unindexed_statements.find_each do |statement|
      IndexAccountStatementJob.perform_later(statement.id)
    end
  end
end
