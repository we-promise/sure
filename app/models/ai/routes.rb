# The routing table: each AI feature's lane, what its models need, its consent
# level and the data it sends. Changing any of these changes what data leaves the box, so it
# goes through review and the architecture tests and can't be changed at runtime.
#
# Feature keys are permanent once released: they appear in config files, `llm_usages.operation`,
# consent records, Langfuse trace names and i18n keys. Every `sends:` key and every consent key
# has a description in config/locales/models/ai/en.yml (test/architecture/ai_routing_matrix_test).
module Ai::Routes
  MATRIX = {
    chat:              { lane: :interactive, needs: %i[tools streaming],        consent: :user,
                         sends: %i[chat_messages looked_up_financial_data stored_document_text] },
    bill_setup:        { lane: :interactive, needs: %i[structured_output],      consent: :user,
                         sends: %i[transaction_dates transaction_amounts transaction_names category_names bill_configuration] },
    # A route entry reads (a model with structured output; vision or documents per way of reading)
    # or transcribes (an OCR model, read before the text model extracts).
    # An OCR model alone can't extract (`requires`): it only transcribes for the model that reads.
    extract_pdf:       { lane: :prompt,      needs: { generation: %i[structured_output], ocr: %i[ocr] }, requires: :generation, consent: :user,
                         sends: %i[uploaded_document] },
    embed:             { lane: :prompt,      needs: %i[embedding],              consent: :user,
                         sends: %i[document_chunks] },   # whole_documents on a vector store (sends_for)
    search_documents:  { lane: :interactive, route_of: :embed, consent_as: :embed, consent: :user,
                         sends: %i[search_query] },
    categorize:        { lane: :background,  needs: { generation: %i[structured_output], judgement: %i[judge] }, consent: :family,
                         sends: %i[transaction_names transaction_notes transaction_amounts transaction_types merchant_names category_names] },
    shadow_categorize: { lane: :background,  shadow_of: :categorize,            consent: :family },
    detect_merchants:  { lane: :background,  needs: %i[structured_output],      consent: :family,
                         sends: %i[transaction_names transaction_notes transaction_amounts transaction_types merchant_names] },
    enhance_merchants: { lane: :background,  needs: %i[structured_output], consent_as: :detect_merchants, consent: :family,
                         sends: %i[merchant_names] }
  }.freeze

  # Each lane's queue. Interactive work runs in the worker's `ai_chat` capsule, the
  # other two in order in the `ai` capsule (config/sidekiq.yml).
  QUEUES = { interactive: "ai_interactive", prompt: "ai_prompt", background: "ai_background" }.freeze

  # The queues before lanes, which the `ai` capsule drains for one release, and the lane their jobs
  # now run in. ai_low_priority held prompt work too (PDF imports, indexing), which mustn't meet
  # the background lane's Busy mid-import, so its jobs wait in the prompt lane. Remove a release
  # after the lanes ship.
  LEGACY_QUEUES = { "ai_high_priority" => :interactive, "ai_low_priority" => :prompt }.freeze

  # The features the routes pages list, in the order every AI page uses: Chat, Categories,
  # Merchants, Bills, PDF import. Documents (`embed`) has its own page.
  PAGE_FEATURES = %i[chat categorize detect_merchants bill_setup extract_pdf].freeze

  # The AI features page's rows, in the same order, Documents last.
  CONSENT_ROWS = (PAGE_FEATURES + %i[embed]).freeze

  # The operator's comparison routes, each run beside its primary and never applied (Ai::Shadow).
  # Each has its own consent, a switch under its primary's row.
  SHADOW_FEATURES = MATRIX.select { |_, spec| spec[:shadow_of] }.keys.freeze

  module_function

  def features = MATRIX.keys

  # The features a page saves with `feature`'s list: those that share its consent row and have a
  # list of their own (enhance_merchants with detect_merchants).
  def saved_with(feature)
    features.select { |other| other != feature.to_sym && consent_key(other) == feature.to_sym && fetch(other)[:needs] }
  end

  def fetch(feature) = MATRIX.fetch(feature.to_sym)

  def queue_for(feature) = QUEUES.fetch(fetch(feature)[:lane])

  # The queues only the worker's AI capsules poll (Ai::Capsule), the legacy ones included.
  def ai_queues = QUEUES.values + LEGACY_QUEUES.keys

  # The lane a job on `queue` runs in, or nil off the AI queues.
  def lane_for_queue(queue) = QUEUES.key(queue.to_s) || LEGACY_QUEUES[queue.to_s]

  # The feature whose route and needs this one uses: a shadow's primary, or search's `embed`.
  def source_of(feature) = fetch(feature).values_at(:shadow_of, :route_of).compact.first || feature.to_sym

  def needs_for(feature) = fetch(source_of(feature)).fetch(:needs)

  # Whether `model` (anything with `capable?`) has what `feature` needs: either part, for a feature
  # with parts.
  def servable_by?(feature, model)
    needs = needs_for(feature)
    needs.is_a?(Hash) ? needs.values.any? { model.capable?(_1) } : model.capable?(needs)
  end

  # Whether `routes` are enough to run `feature`: at least one, and, for a feature that requires a
  # part (PDF import's generation), an entry that does it.
  def runnable?(feature, routes)
    part = fetch(feature)[:requires]
    routes.any? && (part.nil? || routes.any? { _1.model_capable?(needs_for(feature)[part]) })
  end

  # A shadow has its own consent; `consent_as:` puts a feature under another's row.
  def consent_key(feature) = fetch(feature)[:consent_as] || feature.to_sym

  # The consent row a person sees the feature under: a shadow shows under its primary's row.
  # Routing (`route_of:`) doesn't move a feature to another row; only `consent_as:` does.
  def row_key(feature) = consent_key(fetch(feature)[:shadow_of] || feature)

  # The feature an llm_usages.operation counts under where usage is shown: its consent row, or a
  # shadow's own key, so comparisons are told apart from real calls. An older operation that has
  # no row keeps its name.
  def usage_feature(operation)
    key = operation.to_sym
    return operation unless MATRIX.key?(key)

    SHADOW_FEATURES.include?(key) ? key : row_key(key)
  end

  # The consent rows a person sees, one per thing they recognise.
  def consent_keys = features.reject { fetch(_1)[:shadow_of] }.map { consent_key(_1) }.uniq

  # A row whose features run without anyone asking, on everyone's transactions.
  def background?(key) = fetch(key)[:consent] == :family

  # Everything sent under one consent key, so a row's manifest covers its whole group. A family's
  # documents go as text chunks to an embedding model, or whole to a vector store when its `embed`
  # route is one, so moving between the two asks the family again. Without a family, the table's
  # own list.
  def sends_for(key, family: nil)
    sends = MATRIX.select { |feature, _| consent_key(feature) == key.to_sym }
                  .flat_map { |feature, spec| spec[:sends] || fetch(spec[:shadow_of])[:sends] }
                  .uniq
    return sends unless sends.include?(:document_chunks) && embed_on_vector_store?(family)

    sends.map { _1 == :document_chunks ? :whole_documents : _1 }
  end

  def embed_on_vector_store?(family) = family&.ai_routes_for(:embed)&.first&.endpoint&.vector_store? || false

  # The routing and manifest table in docs/llm-guides/ai-pipeline.md (bin/rails ai:routes_doc).
  def doc_table
    rows = MATRIX.map do |feature, spec|
      needs = Ai::Routes.needs_for(feature)
      needs = needs.is_a?(Hash) ? needs.map { |kind, list| "#{kind}: #{list.join(", ")}" }.join("; ") : needs.join(", ")
      row = I18n.t("ai.consent_rows.#{row_key(feature)}")
      row += " (shadow runs)" if spec[:shadow_of]
      sends = Array(spec[:sends] || fetch(spec[:shadow_of])[:sends]).map { I18n.t("ai.sends.#{_1}", locale: :en) }.join("; ")
      "| `#{feature}` | #{spec[:lane]} | #{needs} | #{row} (#{spec[:consent]}) | #{sends} |"
    end
    ([ "| Feature | Lane | Needs | Consent row | Sends |", "|---|---|---|---|---|" ] + rows).join("\n")
  end
end
