# Checks one configured model with the calls production makes: the same transport, headers, proxy,
# timeout and error mapping, on the model's own endpoint. First whether the model is up, then each
# capability it declares that a feature uses. It sends made-up data only, retries nothing, and
# neither skips nor marks down production's routes (Ai::ProbeJob does that with what it found).
#
# An external assistant is only asked for its models: a chat turn would run its agent.
class Ai::Health::Probe
  include Ai::Health::Check

  CAPABILITIES = %i[tools structured_output vision documents ocr embedding judge].freeze
  # A model with one of these answers a chat request.
  CHATS = %i[tools streaming structured_output vision documents].freeze
  # 4xx statuses that mean "not now" or "not you" rather than "not this request", so asking again
  # without the tools would say nothing about them.
  TRANSIENT_HTTP_STATUSES = [ 401, 402, 403, 408, 429 ].freeze

  JUDGE_STATES = { "1" => { name: "SURE HEALTH CHECK GROCERY STORE", amount: "-12.50 USD" } }.freeze
  JUDGE_QUESTIONS = {
    category: { type: :choice, instructions: "Which category fits this transaction?", options: { "Groceries" => "Food and household shopping", "Salary" => "Pay from a job" } }
  }.freeze

  # The error behind a failed reachability check, for Ai::ProbeJob to mark the model down by.
  attr_reader :model, :error

  def initialize(model)
    @model = model.with(endpoint: model.endpoint.with(max_retries: 0))
  end

  # Every check this model gets, the reachability check first.
  def checks = [ reachability, *capabilities ].uniq

  # { check => Ai::Health::Result }. The capabilities are left out when the model can't be reached:
  # each would wait for the same timeout. A model its server doesn't list is still tried, since some
  # gateways don't list every model they serve.
  def call
    results = { reachability => reach }
    return results unless results[reachability].passing? || unlisted?

    (checks - [ reachability ]).each { |name| results[name] = run(name) }
    results
  end

  # Whether the model is up, by the endpoint's `probe_check`. Jev has no models list, so a judgement
  # says so, and a model that doesn't chat answers its own kind of request.
  def reachability
    return :judge if endpoint.protocol == :jev
    return :models if endpoint.probe_check == :models || endpoint.agent?

    CHATS.any? { model.capable?(_1) } ? :chat : (capabilities.first || :models)
  end

  def reach = run(reachability, on_error: ->(error) { @error = error })

  # The server doesn't list this model, or has no models list at all (a 404 for the list itself):
  # the model's own requests may still work, so they're tried.
  def unlisted?
    @error.is_a?(Ai::Error::ModelMissing) || (reachability == :models && @error.is_a?(Ai::Error::Refused))
  end

  private
    def endpoint = model.endpoint
    def transport = @transport ||= Ai::Transport.for(endpoint)

    # What the model declares and a feature would use: page images and PDFs are only read by a model
    # that answers in JSON.
    def capabilities
      return [] if endpoint.agent?
      return [ :judge ] if endpoint.protocol == :jev

      CAPABILITIES.select { model.capable?(_1) }.reject do |name|
        case name
        when :vision, :documents then !model.capable?(:structured_output)
        when :ocr then !transport.ocr?
        when :embedding then !transport.embed?
        when :judge then true
        end
      end
    end

    def run(name, on_error: nil)
      check(name, endpoint:, model:, on_error:) do
        case name
        when :models, :chat, :embedding then transport.probe(model, name)
        when :tools then check_tools
        when :structured_output then read_pdf(Ai::PdfReading::Unit.text(Ai::Health::SyntheticPdf::LINES.join("\n"), page: 1))
        when :vision then read_pdf(Ai::PdfReading::Unit.page(1))
        when :documents then read_pdf(Ai::PdfReading::Unit.pdf(1))
        when :ocr then check_ocr
        when :judge then check_judge
        end
      end
    end

    # The assistant reads data only through function calls, so a model that rejects or ignores
    # `tools` can't run chat even when a plain chat request passes.
    def check_tools
      called = confirming_tools_refusal { transport.probe(model, :tools) }
      raise Failure, :no_tool_call unless called
    end

    # A client error can mean "your tools" or "your request": providers word it differently
    # (OpenRouter answers a bare 404). If the same request lands without the tools, the tools are
    # what was refused.
    def confirming_tools_refusal
      yield
    rescue StandardError => error
      raise unless http_status(error).to_i.between?(400, 499) && !http_status(error).in?(TRANSIENT_HTTP_STATUSES)

      begin
        transport.probe(model, :chat)
      rescue Ai::Error::Busy
        raise # the job runs again once the host is free
      rescue StandardError
        raise error
      end
      raise Failure, :tools_refused
    end

    # The made-up statement through the generation PDF import uses, read the way `unit` says.
    def read_pdf(unit)
      plan = Ai::Plan.new(feature: :probe, lane: :background, routes: [ Ai::Route.new(feature: :probe, model:) ])
      value = Ai::Generations::ReadPdf.new(units: [ unit ], file: synthetic_pdf, family: nil)
                                      .call(batches: 1, plan:, shadow: false, down_marks: false).value!
      raise Failure, :invalid_response unless Ai::Health::SyntheticPdf.valid_result?(value)
    rescue Ai::Error::UnsupportedInput
      raise Failure, :images_refused
    rescue DocumentFile::Error => error
      raise_render_failure(error)
    end

    def check_ocr
      pages = synthetic_pdf.page_images(pages: [ 1 ]).map { Ai::Attachment.page(_1) }
      text = transport.ocr(Ai::Transport::Base::OcrRequest.new(feature: :probe, model:, pages:)).text
      raise Failure, :invalid_response unless text.match?(/statement/i)
    rescue DocumentFile::Error => error
      raise_render_failure(error)
    end

    def check_judge
      transport.judge(Ai::Transport::Base::JudgeRequest.new(feature: :probe, model:, states: JUDGE_STATES, questions: JUDGE_QUESTIONS))
    end

    # A missing pdftoppm needs installing; anything else needs looking into.
    def raise_render_failure(error) = raise(Failure, error.code == :missing_binary ? :missing_binary : :render_failed)

    def synthetic_pdf = DocumentFile.new(Ai::Health::SyntheticPdf.bytes)
end
