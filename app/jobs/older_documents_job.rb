# Moves a family's older search copies, made with an embedding model, key or store no longer in
# use, into the store in use now ("reindex"), or deletes them ("delete"), on `embed`'s lane. Each
# copy is handled under its row lock, so a second job queued by a second click skips it. A re-index
# also indexes the stored statements that have no copy yet.
class OlderDocumentsJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:embed) }

  ACTIONS = %w[reindex delete].freeze

  def perform(family, action)
    return unless ACTIONS.include?(action)

    reindex = action == "reindex"
    return if reindex && !family.embedding_allowed?

    family.older_documents.find_each do |document|
      move(family, document, reindex:)
    end
    family.index_stored_statements_later if reindex
  end

  private
    def move(family, document, reindex:)
      document.with_lock do
        next unless family.older_documents.exists?(document.id)

        # A file never attached to its store isn't a search copy: there's nothing to re-index.
        if reindex && document.metadata.to_h["cleanup_error"].blank?
          family.reindex_document(document)
        else
          family.delete_older_document(document)
        end
      end
    rescue StandardError => e
      DebugLogEntry.capture(category: "documents", level: "warn", message: "Older document copy not moved: #{e.class}: #{e.message}",
                            source: "OlderDocumentsJob", family:, metadata: { family_document_id: document.id, reindex: })
    end
end
