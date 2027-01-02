# Waits for an asynchronous vector store (OpenAI's) to index a document, and records how it went:
# `ready` once it can be found, `unreadable` for an empty index (a scan, which file search can't
# read), `error` when indexing failed. Indexing takes ~6 s a statement; the job looks again every
# POLL_INTERVAL, MAX_POLLS times, on `embed`'s lane.
class VectorStore::IndexStatusJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:embed) }

  POLL_INTERVAL = 5.seconds
  MAX_POLLS = 120   # ten minutes

  discard_on ActiveJob::DeserializationError

  def perform(document, polls = 1)
    # A retry after the result was saved but the older copy wasn't settled.
    return settle(document) if document.status.in?(%w[ready unreadable error]) && !document.metadata.to_h["indexing_timeout"]
    return unless document.status == "processing"

    @file_id = document.provider_file_id
    family = document.family
    return record_error(document, "vector store no longer configured") if family.document_store_id(document).blank?

    # Another store can't speak for this one's file (pgvector would call any id ready).
    accepted_by = document.metadata.to_h["vector_store"]
    adapter = family.document_adapter(document)
    if adapter.nil?
      message = accepted_by.present? ? "the vector store changed from #{accepted_by} while it indexes" : "vector store no longer configured"
      return record_error(document, message)
    end

    response = adapter.file_status(store_id: family.document_store_id(document), file_id: @file_id)
    status = response.success? ? response.data[:status] : "processing"

    case status
    when "processing"
      return record_timeout(document) if polls >= MAX_POLLS

      enqueue_next_poll(document, polls)
    when "error"
      record_error(document, response.data[:error])
    else
      settle(document) if record(document) { document.update!(status:) }
    end
  end

  private
    # Saves a result under the row lock, which reloads the row: polls overlap, and a re-index can
    # have put another file on it, so a result counts only for the file that was asked about while
    # it's still processing. Returns whether it did.
    def record(document)
      document.with_lock do
        next false unless document.status == "processing" && document.provider_file_id == @file_id

        yield
        true
      end
    end

    def record_error(document, message)
      settle(document) if record(document) { document.mark_error!(message) }
    end

    # The older copy a re-index replaced first: putting it back needs the document's kept file.
    def settle(document)
      document.family.settle_older_copy(document)
      document.purge_settled_file
    end

    # A provider that is still processing after the poll cap is not a bad document. Keep the
    # timeout recoverable: a later reread calls FamilyDocument#poll_index_later, which resumes
    # polling once the provider has had time to finish.
    def record_timeout(document)
      timed_out = record(document) do
        document.update!(status: "error", metadata: document.metadata.to_h.merge(
          "error" => "indexing didn't finish", "indexing_timeout" => true
        ))
      end
      return unless timed_out

      document.family.note_indexing_failure
      document.purge_settled_file
    end

    # A rejected requeue leaves the row processing; poll_index_later can recover it.
    def enqueue_next_poll(document, polls)
      self.class.set(wait: POLL_INTERVAL).perform_later(document, polls + 1)
    rescue StandardError => e
      Rails.logger.warn("[VectorStore::IndexStatusJob] couldn't requeue poll for document #{document.id}: #{e.class}")
    end
end
