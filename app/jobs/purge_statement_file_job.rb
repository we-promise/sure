# Drops a statement's file once nothing needs it, for a household that doesn't keep statement files.
class PurgeStatementFileJob < ApplicationJob
  queue_as :low_priority

  def perform(statement)
    statement.purge_original_file_if_settled
  end
end
