# The one input step before a generation reads an uploaded document (a DocumentFile: a PDF or a
# photo): which way it's read, and in which order.
#
#   :pdf     the PDF itself, when the model has `documents` and the file is within the preset's
#            inline limits (Anthropic and OpenAI's own API)
#   :text    the text layer (DocumentFile#text_pages), page by page, packed into batches by tokens
#   :images  page images at 150 dpi, or the cleaned photo, when the model has `vision`
#   :ocr     an OCR route entry (a model with `ocr`) transcribes the pages, then the text model
#            reads the transcription like a text layer
#
# A photo is a one-page document with no text layer, so it's read as an image or through OCR.
# Statements (`extract_pdf`) use `extract` and `read`; another feature reads through `answer`, or
# `as_generation` inside Ai::GenerationJob, on `extract_pdf`'s routes when its matrix row says
# `route_of: :extract_pdf`. `max_pages:` refuses a longer file before anything is rendered or sent.
#
# Auto tries them in that order, starting from `start:`, the way that last passed for the same
# account and model (Ai::PdfReading::Remembered). A way it can't use is skipped: an empty text
# layer is never sent. A statement whose extraction fails its checks moves on to the next way;
# when nothing passes, the best extraction is kept and flagged for review, never dropped (#3105,
# #1753). "Read as" (`read_as:`) runs one way only.
class Ai::PdfReading
  WAYS = %i[pdf text images ocr].freeze
  READ_AS = %i[auto pdf images ocr text].freeze
  # Errors that end one way and move to the next: the model can't take this input, or its
  # answer wasn't usable. An outage isn't one of them: reading another way won't get round it.
  NEXT_WAY = [ Ai::Error::Refused, Ai::Error::InvalidOutput, Ai::Error::ContextTooLong, Ai::Error::Unavailable ].freeze
  # Failures that pass on their own, which Ai::GenerationJob retries: `answer` raises them even with
  # an answer in hand, since reading again may get one that passes.
  OUTAGES = [ Ai::Error::RateLimited, Ai::Error::Timeout, Ai::Error::Upstream, Ai::Error::Unreachable, Ai::Error::Busy ].freeze
  # Characters per text unit: a page longer than this is split, so a small local model's window
  # (2,048 tokens by default) still takes one unit (#808).
  MIN_CHUNK_CHARS = 2_000
  # Batches ReadPdf may read to find a statement past a generic cover page.
  CLASSIFY_BATCHES = 3
  # The document types whose transactions are extracted.
  STATEMENT_TYPES = %w[bank_statement credit_card_statement].freeze
  # Characters per text unit for a model whose window isn't known.
  UNKNOWN_WINDOW_CHUNK_CHARS = 3_000
  # One page can exceed the renderer's size limit while the rest render. Those failures leave that
  # page untranscribed; a missing renderer or unreadable file is failure of the way as a whole.
  PAGE_LOCAL_RENDER_ERRORS = %i[too_large blank_page timeout failed].freeze
  # DocumentFile::Error's codes as reasons the import page has text for; any other is `render_failed`.
  RENDER_REASONS = { missing_binary: :missing_binary, too_large: :page_too_large, unreadable: :unreadable,
                     unsupported: :unsupported_file }.freeze

  # `route` answered last; `model` is its name, which is what's stored.
  Outcome = Data.define(:value, :way, :route, :checks, :attempts) do
    def model = route&.model&.name
    def passed? = checks.nil? || checks.passed?
  end

  # Whether `answer`'s caller accepted the value: what Remembered learns from.
  Accepted = Data.define(:passed) do
    def passed? = passed
    def to_h = { passed:, settled: passed }
  end

  # The OCR text layer, and the pages no route could transcribe: those rows can still net to the
  # printed balances, so an extraction from this text is flagged incomplete.
  Transcription = Data.define(:pages, :untranscribed_pages) do
    def text = pages.join("\n")
  end

  attr_reader :file, :family, :user, :feature, :max_pages

  # What the route can do before a file is chosen, for the "Read as" options: each way with why
  # the route can't, or nil. Text and Auto are always offered; the file decides the rest.
  def self.route_reasons(family:, user: nil)
    plan = Ai::Router.new(family:, user:).resolve(:extract_pdf)
    return WAYS.index_with { :not_configured } unless plan.is_a?(Ai::Plan)

    models = plan.routes.map(&:model)
    readers = models.select { _1.capable?(:structured_output) }
    { pdf: (:needs_documents unless readers.any? { _1.capable?(:documents) }), text: nil,
      images: (:needs_vision unless readers.any? { _1.capable?(:vision) }),
      ocr: (:needs_ocr_route unless models.any? { _1.capable?(:ocr) } && readers.any?) }
  end

  # file: a DocumentFile; feature: whose plan (routes, lane, consent) the reading runs on;
  # max_pages: the most pages the feature reads, or nil for no limit.
  def initialize(file:, family:, user: nil, feature: :extract_pdf, max_pages: nil)
    @file, @family, @user, @feature, @max_pages = file, family, user, feature.to_sym, max_pages
  end

  # The feature's plan, or Ai::Error::Unavailable with the router's reason.
  def plan
    @plan ||= Ai::Router.new(family:, user:).resolve(feature)
    raise Ai::Error::Unavailable, @plan.reason unless @plan.is_a?(Ai::Plan)

    @plan
  end

  # The model the generations go to first: what Auto's tuning is keyed by.
  def model = text_routes.first&.model

  # Each way, with why it can't be used here, or nil when it can.
  def ways = WAYS.index_with { reason_for(_1) }

  # Whether this file can be read `way`, checking that way alone.
  def usable?(way) = reason_for(way.to_sym).nil?

  # The ways to try, in order. `start` comes first when it's usable (Auto's tuning).
  def order(read_as = :auto, start: nil)
    read_as = read_as.to_s.presence&.to_sym || :auto
    raise ArgumentError, "unknown way #{read_as.inspect}" unless READ_AS.include?(read_as)
    return [ read_as ] if read_as != :auto

    usable = WAYS.select { ways[_1].nil? }
    start = start&.to_sym
    usable.include?(start) ? [ start ] + (usable - [ start ]) : usable
  end

  # The statement's extraction (ExtractBankStatement), checked, from the first way that passes.
  def extract(read_as: :auto, start: nil, cancelled: nil)
    attempts = []
    best = nil
    each_way(read_as, start:, attempts:, cancelled:, keep: -> { best }) do |way, units, source, untranscribed_pages|
      result = Ai::Generations::ExtractBankStatement.new(units:, file:, all_pages: untranscribed_pages.blank?, family:, user:).call(plan: plan_for(way), cancelled:)
      result.value!

      balances = printed_balances(source)
      # The checks reconcile against the balances printed in the text layer. Keep those values in
      # the retained extraction too: PdfImport#extract_transactions stores them as the statement's
      # balances, and the model's own figures can be wrong even when the rows reconcile.
      value = balances.empty? ? result.value : result.value.merge(balances)
      checks = Ai::Generations::ExtractBankStatement.checks(value, source:, balances:)
                                                    .with(complete: result.skipped.empty? && result.remaining.empty? && untranscribed_pages.blank?)
      outcome = Outcome.new(value:, way:, route: result.route, checks:, attempts:)
      attempts << { way:, checks: checks.to_h }
      return outcome unless checks.worth_another_way? || balances_unknown?(checks, source)

      best = outcome if best.nil? || checks.score > best.checks.score
      nil
    end
    best || raise_unavailable(attempts, read_as)
  end

  # What the document is (ReadPdf), from the first way that answers. A batch at a time: the first
  # is usually enough, but a cover page can say nothing, so later batches are read, up to
  # CLASSIFY_BATCHES, until one says it's a statement. Otherwise the first batch's answer stands.
  def read(read_as: :auto, cancelled: nil)
    attempts = []
    each_way(read_as, attempts:, cancelled:) do |way, units, _source, untranscribed_pages|
      first = nil
      document_units = units
      CLASSIFY_BATCHES.times do
        begin
          result = Ai::Generations::ReadPdf.new(units:, document_units:, file:, all_pages: untranscribed_pages.blank?, family:, user:)
                                           .call(batches: 1, plan: plan_for(way), cancelled:)
          result.value!
        rescue Ai::Error::Cancelled
          raise
        rescue Ai::Error::Base, DocumentFile::Error => error
          # A lookahead past a generic cover page can fail on its own. The first batch's answer
          # stands; a failure before any answer ends this way.
          raise error if first.nil?

          break
        end
        first ||= result
        if STATEMENT_TYPES.include?(result.value[:document_type])
          first = result
          break
        end
        break if result.remaining.empty?

        units = result.remaining
      end

      attempts << { way: }
      return Outcome.new(value: first.value, way:, route: first.route, checks: nil, attempts:)
    end
    raise_unavailable(attempts, read_as)
  end

  # The first value `accept` takes from `generation_class` (an Ai::Generation that includes
  # Ai::PdfReading::Pages), reading the file each way in Auto's order from `start`. An answer
  # missing pages no route could read isn't accepted. When none is accepted, the first answer is
  # kept; when nothing answers, Ai::Error::Unavailable says why. An outage part-way through raises
  # Ai::Error::Upstream rather than return part of the file, and an outage on a later way is
  # raised too rather than end with the kept answer, so Ai::GenerationJob reads it again. So is an
  # OCR route's timeout that left pages untranscribed, unless another way's answer is accepted.
  # `args` go to the generation with the units and file.
  def answer(generation_class, start: nil, cancelled: nil, accept: ->(_value) { true }, **args)
    attempts = []
    kept = nil
    each_way(:auto, start:, attempts:, cancelled:, keep: -> { kept }, raise_outages: true) do |way, units, _source, untranscribed_pages|
      all_pages = untranscribed_pages.blank?
      result = generation_class.new(units:, file:, family:, user:, all_pages:, **args).call(plan: plan_for(way), cancelled:)
      result.value!
      raise Ai::Error::Upstream, "#{result.remaining.size} of #{units.size} units unanswered after an outage" if result.remaining.any?

      # A blank text-layer page can be a scan, and an OCR page no route read is missing too: the
      # answer can't be the whole document's.
      accepted = result.skipped.empty? && all_pages && accept.call(result.value)
      attempts << { way:, passed: accepted }
      outcome = Outcome.new(value: result.value, way:, route: result.route, checks: Accepted.new(accepted), attempts:)
      return outcome if accepted

      kept ||= outcome
      nil
    end
    raise Ai::Error::Timeout, "OCR timed out on pages #{@ocr_timed_out_pages.join(", ")}" if @ocr_timed_out_pages.present?

    kept || raise_unavailable(attempts, :auto)
  end

  # `answer` as one step of Ai::GenerationJob, for a requester's `ai_generation`; `options` go to
  # `answer`.
  def as_generation(generation_class, **options) = Ai::PdfReading::Generation.new(self, generation_class, **options)

  delegate :text_pages, :text_layer?, to: :file

  # nil for a file that can't be opened; the reason is kept for the error Auto raises.
  def page_count
    return @page_count if defined?(@page_count)

    @page_count = file.page_count
  rescue DocumentFile::Error => error
    @page_count = nil
    @page_count_error = error.code
    nil
  end

  private
    # `keep` answers whether an extraction is already in hand: an outage on a later way (a 5xx, a
    # timeout, an unreachable server) then ends the search with that extraction, flagged, rather
    # than failing the import. With nothing in hand, or with raise_outages, the outage is raised
    # to the caller.
    def each_way(read_as, attempts:, start: nil, cancelled: nil, keep: -> { nil }, raise_outages: false)
      if max_pages
        # A count that can't be read isn't zero: the PDF itself could still go to a model.
        raise Ai::Error::Unavailable.new(render_reason(@page_count_error), code: @page_count_error) if page_count.nil?
        raise Ai::Error::Unavailable, :too_many_pages if page_count > max_pages
      end

      order(read_as, start:).each do |way|
        reason = reason_for(way)
        if reason
          attempts << { way:, error: reason }
          next
        end

        begin
          units, source, untranscribed_pages = units_for(way, cancelled:)
          yield way, units, source, untranscribed_pages
        rescue Ai::Error::Cancelled
          raise   # a cancellation ends the whole import, not just this way
        rescue *NEXT_WAY => error
          attempts << { way:, error: error.is_a?(Ai::Error::Unavailable) ? error.reason : error.class.name.demodulize }
        rescue DocumentFile::Error => error
          # The pages couldn't be rendered (pdftoppm missing, a page too large): another way may
          # still read the file, and an extraction in hand is kept.
          Rails.logger.warn("[Ai::PdfReading] #{way}: #{error.message}")
          attempts << { way:, error: render_reason(error.code), render_error: error.code }
        rescue Ai::Error::Base => error
          raise unless keep.call
          raise if raise_outages && OUTAGES.any? { error.is_a?(_1) }

          attempts << { way:, error: error.class.name.demodulize }
          break
        end
      end
    end

    # A way asked for by name gives its own reason (a scan too large for the PDF limits is
    # `too_large`). Under Auto, a scan nothing on the route can read says why, the size first, and
    # otherwise `no_text_layer`; a file with text gives the last way's reason. A failed renderer's
    # code stays on the error for the admin's status page.
    def raise_unavailable(attempts, read_as)
      render_error = attempts.filter_map { _1[:render_error] }.last || @page_count_error
      last_reason = attempts.filter_map { _1[:error] }.last
      reason =
        if read_as.to_s == "images" && last_reason == "UnsupportedInput" then :needs_vision
        elsif WAYS.include?(read_as.to_s.presence&.to_sym) then last_reason
        elsif text_layer? then last_reason || ways.values.compact.first
        elsif render_error.in?(%i[too_large unreadable unsupported]) then render_reason(render_error)
        elsif file.image? then last_reason || :needs_vision
        elsif ways[:pdf] == :too_large then :too_large
        else render_error ? render_reason(render_error) : :no_text_layer
        end
      raise Ai::Error::Unavailable.new(reason || :no_way_to_read, code: render_error)
    end

    def render_reason(code) = RENDER_REASONS.fetch(code, :render_failed)

    def reason_for(way)
      case way
      when :pdf
        return :not_a_pdf unless file.pdf?
        return :needs_documents unless text_routes.any? { _1.model.capable?(:documents) }

        :too_large unless text_routes.any? { _1.model.capable?(:documents) && fits?(_1) }
      when :text then :no_text_layer unless text_layer?
      when :images
        return :needs_vision unless text_routes.any? { _1.model.capable?(:vision) }

        :unreadable unless page_count
      when :ocr
        return :needs_ocr_route unless ocr_routes.any?

        :unreadable unless page_count
      end
    end

    # [units, the text the model reads or nil, pages nothing read: no OCR route could transcribe
    # them, or the text layer was empty for a page that may still hold a scan].
    def units_for(way, cancelled: nil)
      case way
      when :pdf then [ [ Ai::PdfReading::Unit.pdf(page_count || 1) ], nil, [] ]
      when :text then text_units(text_pages)
      when :images then [ (1..page_count).map { Ai::PdfReading::Unit.page(_1) }, nil, [] ]
      when :ocr
        transcription = transcribe(cancelled:)
        units, source = text_units(transcription.pages)
        [ units, source, transcription.untranscribed_pages ]
      end
    end

    def text_units(pages)
      limit = chunk_chars
      units, blank_pages = [], []
      pages.each_with_index do |text, index|
        if text.blank?
          blank_pages << index + 1
          next
        end
        position = 0
        while position < text.length
          finish = [ position + limit, text.length ].min
          if finish < text.length
            newline = text.rindex("\n", finish - 1)
            finish = newline + 1 if newline && newline >= position
          end
          units << Ai::PdfReading::Unit.text(text[position...finish], page: index + 1)
          position = finish
        end
      end
      raise Ai::Error::Unavailable, :no_text_layer if units.empty?

      # A blank text page can be a scan with no text layer. It isn't in skipped or remaining, so
      # report it here or a mixed PDF would be marked complete with transactions missing.
      [ units, pages.join("\n"), blank_pages ]
    end

    # Half the model's window for one unit, so the prompt and the answer still fit.
    def chunk_chars
      budget = model && Ai::Batch.budget_for(model, 0)
      budget ? [ budget * 2, MIN_CHUNK_CHARS ].max : UNKNOWN_WINDOW_CHUNK_CHARS
    end

    # One OCR request per page: a local OCR model takes ~45 s a page on CPU, so each request
    # keeps within the endpoint's timeout, and Mistral and Cohere bill per page anyway. A page a
    # route can't read goes to the next route; a route that times out is skipped for later pages.
    # A page no route can read is left blank and counted, so Auto can still extract from the rest
    # and flag the result incomplete. Pages lost to a timeout are kept apart for `answer`, which
    # raises the timeout for the job to retry rather than keep part of the document.
    def transcribe(cancelled: nil)
      return @transcription if @transcription

      routes = ocr_routes
      # Marked down by another worker since reason_for(:ocr) found it: this way ends, before rendering.
      raise Ai::Error::Unavailable, :needs_ocr_route if routes.empty?

      untranscribed = []
      timed_out = []
      @ocr_timed_out_pages = []
      pages = (1..page_count).map do |number|
        raise Ai::Error::Cancelled, "cancelled" if cancelled&.call

        text, reason = transcribe_page(number, routes, timed_out:, cancelled:)
        untranscribed << number unless text
        @ocr_timed_out_pages << number if reason == :timeout
        text || ""
      end
      transcription = Transcription.new(pages:, untranscribed_pages: untranscribed)
      # A scan whose every page failed is no text layer: don't cache it, so Auto can try another
      # way (and a later call can retry) rather than reusing an empty transcription.
      @transcription = transcription if pages.any?(&:present?)
      transcription
    end

    # [the page's text, or nil when every route refused or couldn't read it; why not: :unrendered
    # (pdftoppm's own timeout included, which retrying the job won't help), :timeout when an OCR
    # route that timed out this run might have read it, or :unreadable].
    def transcribe_page(number, routes, timed_out:, cancelled:)
      page = begin
        file.page_images(pages: [ number ]).first
      rescue DocumentFile::Error => error
        raise unless error.code.in?(PAGE_LOCAL_RENDER_ERRORS)

        Rails.logger.warn("[Ai::PdfReading] OCR page #{number} couldn't be rendered: #{error.code}")
        return [ nil, :unrendered ]
      end
      routes.each do |route|
        next if timed_out.include?(route) || Ai::DownMarks.down?(route)
        raise Ai::Error::Cancelled, "cancelled" if cancelled&.call

        begin
          request = Ai::Transport::Base::OcrRequest.new(feature:, family:, model: route.model, pages: [ Ai::Attachment.page(page) ])
          text = route.transport.ocr(request).text.to_s.strip
          return [ text, nil ] if text.present?

          Rails.logger.warn("[Ai::PdfReading] OCR page #{number}: #{route.model.name} returned no text")
        rescue *NEXT_WAY, Ai::Error::Timeout => error
          # A refusal, unusable answer or timeout ends this route's try at this page, not the
          # whole way: a later OCR route may still transcribe it. A timed-out route is slow enough
          # that retrying it on every later page risks the whole job, so skip it for this run.
          # Never log the provider's message: it can carry account numbers or other identifiers.
          timed_out << route if error.is_a?(Ai::Error::Timeout)
          Rails.logger.warn("[Ai::PdfReading] OCR page #{number} on #{route.model.name}: #{error.class.name} (status=#{error.status.inspect})")
        end
      end
      [ nil, timed_out.any? ? :timeout : :unreadable ]
    end

    def text_routes = plan.routes.select { _1.model.capable?(:structured_output) }

    # Each document route takes the PDF only within its own limits: a later route with higher
    # limits can still read a file the first can't, and failover never sends it to one that can't.
    def plan_for(way)
      return plan unless way == :pdf

      plan.with(routes: plan.routes.reject { _1.model.capable?(:documents) && !fits?(_1) })
    end

    def fits?(route)
      limits = route.endpoint.pdf_limits
      limits.nil? || (file.bytesize <= limits[:bytes] && page_count.to_i <= limits[:pages])
    end

    # The first live OCR route, then any others: one model's refusal at a page needn't lose it.
    def ocr_routes
      primary = ocr_route
      return [] unless primary

      [ primary, *plan.routes.select { _1.model.capable?(:ocr) && _1 != primary && !Ai::DownMarks.down?(_1) } ]
    end

    def ocr_route = plan.routes.find { _1.model.capable?(:ocr) && !Ai::DownMarks.down?(_1) }

    # The balances printed on the statement, by #4054's parser: from its text layer, else from the
    # text the model read (an OCR transcription). Models write figures to fit their rows, so
    # `reconciles` trusts these over the model's.
    # Only balances failed, and nothing shows the statement prints none: no text to look in (a scan
    # read as images), so another way (OCR) may still find them.
    def balances_unknown?(checks, source)
      checks.failed == %i[balances] && !text_layer? && source.blank?
    end

    # A source with both balances wins over one with only one of them.
    def printed_balances(source)
      parsed = [ text_pages.join("\n"), source ].compact.uniq.map { parsed_balances(_1) }
      parsed.find { _1.size == 2 } || parsed.find(&:present?) || {}
    end

    # The figures as printed, from the summary table or else the labels, as the parser's
    # balances_for picks them, but with no currency required: the checks compare amounts. Both
    # must carry the same currency mark, or none. A CR or DR marker stays unsigned, as for a
    # statement with no account.
    def parsed_balances(text)
      readings = AccountStatement::TextMetadataParser.parse(text)&.balance_readings.to_h
      pair = readings.values_at("summary_table", "labels").compact.find do |candidate|
        AccountStatement::BALANCE_FIELDS.map { candidate.dig(_1, "currency") }.uniq.size == 1
      end
      return {} unless pair

      AccountStatement::BALANCE_FIELDS.to_h { |field| [ field.to_sym, pair.dig(field, "amount")&.then { BigDecimal(_1) } ] }.compact
    rescue StandardError
      {}
    end
end
