# Moves a family's older search copies, made with an embedding model, key or store no longer in
# use, into the store in use now ("reindex"), or deletes them ("delete"), on `embed`'s lane. Each
# copy is claimed first (FamilyDocument#claim_for_moving!), so its upload runs outside the row lock
# and a second job queued by a second click skips it. A re-index also indexes the stored statements
# that have no copy yet.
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
      return unless document.claim_for_moving! { family.older_documents.exists?(document.id) }

      begin
        # A file never attached to its store isn't a search copy: there's nothing to re-index.
        if reindex && document.metadata.to_h["cleanup_error"].blank?
          family.reindex_document(document)
        else
          family.delete_older_document(document)
        end
      ensure
        document.release_moving_claim!
      end
    rescue StandardError => e
      family.note_indexing_failure(e) if reindex
      # The class only: a provider's message can quote its request.
      DebugLogEntry.capture(category: "documents", level: "warn", message: "Older document copy not moved: #{e.class}",
                            source: "OlderDocumentsJob", family:, metadata: { family_document_id: document.id, reindex: })
    end
end
