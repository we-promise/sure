require "test_helper"

# Another feature reading an upload through Ai::PdfReading, as the receipt features will: on
# extract_pdf's routes (`route_of`), with its own lane and consent, a photo as a one-page
# document, a page cap, `answer`, and `as_generation` inside Ai::GenerationJob.
class Ai::PdfReading::FeatureReadingTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  ai_capsule!

  ROW = { lane: :prompt, route_of: :extract_pdf, consent: :user, sends: %i[uploaded_document] }.freeze
  ANSWER = { document_type: "other", summary: "A receipt from the corner shop", extracted_data: nil }.freeze

  class ReadReceipt < Ai::Generations::ReadPdf
    feature :read_receipt
    MAX_PAGES = 5
  end

  # A requester as a receipt feature writes one: the reading is its generation.
  class Requester
    class_attribute :file, :heard

    def self.from_ai_job(window:, family_id:, user_id:)
      new(Family.find(family_id), User.find(user_id), window)
    end

    def initialize(family, user, window)
      @family, @user, @window = family, user, window
    end

    # Its record comes from the run's window, so the run ends with this step.
    def ai_generation
      return if @window.take_matching { _1 }.empty?

      @generation ||= Ai::PdfReading.new(file:, family: @family, user: @user, feature: :read_receipt, max_pages: ReadReceipt::MAX_PAGES)
                                    .as_generation(ReadReceipt)
    end

    def apply_ai(result)
      heard << [ :applied, result.value[:summary], @generation.outcome.way, result.route&.model&.name ]
      1
    end

    def ai_finished(count) = heard << [ :finished, count ]
    def ai_failed(error) = heard << [ :failed, error.class.name.demodulize ]
    def ai_cancelled? = false
    def ai_correlation_id = nil
  end

  setup do
    use_ai_routes
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @photo = file_fixture("photos/rotated.jpg").binread
  end

  test "a feature routed to extract_pdf takes its routes and needs, and keeps its own lane and consent" do
    with_receipt_row do
      plan = Ai::Router.new(family: @family, user: @user).resolve(:read_receipt)

      assert_equal :read_receipt, plan.feature
      assert_equal :prompt, plan.lane
      assert_equal Ai::Router.new(family: @family, user: @user).resolve(:extract_pdf).routes.map(&:model), plan.routes.map(&:model)
      assert_equal Ai::Routes.needs_for(:extract_pdf), Ai::Routes.needs_for(:read_receipt)

      @user.update!(ai_enabled: false)
      assert_equal :user_disabled, Ai::Router.new(family: @family, user: @user).resolve(:read_receipt).reason
      assert Ai::Router.new(family: @family, user: @user).resolve(:extract_pdf).is_a?(Ai::Plan), "an upload asks for extract_pdf itself"
    end
  end

  test "a photo is read as its cleaned image by a vision model, under the feature's own name" do
    requests = stub_ai(:read_receipt, returns: ANSWER)

    outcome = with_receipt_row { with_reading_routes(vision_model) { reading(photo_file).answer(ReadReceipt) } }

    assert_equal [ :images, "qwen3-vl" ], [ outcome.way, outcome.model ]
    attachment = requests.sole.attachments.sole
    assert_equal [ "image/jpeg", "page-1.jpg" ], [ attachment.content_type, attachment.filename ]
    assert_equal photo_file.clean_image, attachment.data
    assert_empty Vips::Image.new_from_buffer(attachment.data, "").get_fields.grep(/exif|GPS/), "no location leaves Sure"
  end

  test "with no vision model, OCR transcribes the photo and the text model reads it" do
    requests = stub_ai(:read_receipt) do |request|
      next "CORNER SHOP\nMilk 1.20\nTOTAL 1.20" if request.is_a?(Ai::Transport::Base::OcrRequest)

      ANSWER
    end

    outcome = with_receipt_row { with_reading_routes(text_model, ocr_model) { reading(photo_file).answer(ReadReceipt) } }

    assert_equal :ocr, outcome.way
    ocr = requests.grep(Ai::Transport::Base::OcrRequest).sole
    assert_equal [ "image/jpeg" ], ocr.pages.map(&:content_type)
    assert_match "TOTAL 1.20", requests.last.input
  end

  test "with neither, the photo can't be read and nothing is sent" do
    requests = stub_ai(:read_receipt, returns: ANSWER)

    error = with_receipt_row do
      with_reading_routes(text_model) { assert_raises(Ai::Error::Unavailable) { reading(photo_file).answer(ReadReceipt) } }
    end

    assert_equal :needs_vision, error.reason
    assert_empty requests
  end

  test "a file over the feature's page cap is refused before anything is rendered or sent" do
    requests = stub_ai(:read_receipt, returns: ANSWER)
    DocumentFile::PageImages.expects(:render).never
    file = DocumentFile.new("%PDF")
    file.stubs(:page_count).returns(6)

    error = with_receipt_row { assert_raises(Ai::Error::Unavailable) { reading(file, max_pages: 5).answer(ReadReceipt) } }

    assert_equal :too_many_pages, error.reason
    assert_empty requests
  end

  test "a capped reading of a file whose pages can't be counted is refused, not sent whole" do
    requests = stub_ai(:read_receipt, returns: ANSWER)
    file = DocumentFile.new("%PDF-broken")
    file.stubs(:page_count).raises(DocumentFile::Error.new("PDF does not contain EOF marker", code: :unreadable))

    error = with_receipt_row do
      with_reading_routes(documents_model) { assert_raises(Ai::Error::Unavailable) { reading(file).answer(ReadReceipt) } }
    end

    assert_equal :unreadable, error.reason
    assert_empty requests
  end

  test "an outage part-way through raises for the job to retry, rather than answer from the pages read" do
    answers = [ ANSWER ]
    stub_ai(:read_receipt) { answers.shift || raise(Ai::Error::Upstream.new("bad gateway", status: 502)) }

    with_receipt_row do
      with_reading_routes(vision_model.with(batch_size: 1)) do
        assert_raises(Ai::Error::Upstream) { reading(two_page_pdf).answer(ReadReceipt) }
      end
    end
  end

  test "an answer missing a page that couldn't be rendered isn't accepted" do
    file = two_page_pdf
    DocumentFile::PageImages.stubs(:render).with(anything, pages: [ 2 ]).raises(DocumentFile::Error.new("page 2 is too large", code: :too_large))
    stub_ai(:read_receipt, returns: ANSWER)

    outcome = with_receipt_row do
      with_reading_routes(vision_model.with(batch_size: 1)) { reading(file).answer(ReadReceipt) }
    end

    assert_equal [ :images, false ], [ outcome.way, outcome.passed? ]
  end

  test "as a generation, the result names the route that answered, not the first with its model's name" do
    first = vision_model
    second = vision_model.with(endpoint: first.endpoint.with(name: :vision_backup, base_url: "http://backup.local:8080/v1"))
    stub_ai(:read_receipt) do |request|
      raise Ai::Error::Upstream.new("bad gateway", status: 502) if request.model.endpoint.name == "vision"

      ANSWER
    end

    result = with_receipt_row { with_reading_routes(first, second) { reading(photo_file).as_generation(ReadReceipt).call } }

    assert_equal "vision_backup", result.route.model.endpoint.name
  end

  test "an answer the feature doesn't accept moves on to the next way, and the first is kept when none is" do
    answers = [ "first", "second" ].map { ANSWER.merge(summary: _1) }
    stub_ai(:read_receipt) do |request|
      next "TOTAL 1.20" if request.is_a?(Ai::Transport::Base::OcrRequest)

      answers.shift
    end

    outcome = with_receipt_row do
      with_reading_routes(vision_model, ocr_model) { reading(photo_file).answer(ReadReceipt, accept: ->(_value) { false }) }
    end

    assert_equal [ "first", :images ], [ outcome.value[:summary], outcome.way ]
    assert_not outcome.passed?
    assert_equal [ [ :images, false ], [ :ocr, false ] ], outcome.attempts.map { [ _1[:way], _1[:passed] ] }
  end

  test "as a generation, the reading runs in one Ai::GenerationJob step and the requester hears once" do
    stub_ai(:read_receipt, returns: ANSWER)
    Requester.file = photo_file
    Requester.heard = []

    with_receipt_row do
      with_reading_routes(vision_model) do
        perform_enqueued_jobs { Ai::GenerationRun.enqueue(:read_receipt, family: @family, ids: [ SecureRandom.uuid ], user_id: @user.id) }
      end
    end

    assert_equal [ [ :applied, ANSWER[:summary], :images, "qwen3-vl" ], [ :finished, 1 ] ], Requester.heard
    assert_equal 0, Ai::GenerationRun.count
  end

  test "a reading that fails in the job ends the run through the requester" do
    Requester.file = photo_file
    Requester.heard = []

    with_receipt_row do
      with_reading_routes(text_model) do
        perform_enqueued_jobs { Ai::GenerationRun.enqueue(:read_receipt, family: @family, ids: [ SecureRandom.uuid ], user_id: @user.id) }
      end
    end

    assert_equal [ [ :failed, "Unavailable" ] ], Requester.heard
  end

  test "PdfImport remembers the way that worked through the shared concern" do
    import = imports(:pdf_with_rows)
    route = Ai::Route.new(feature: :read_receipt, model: text_model)
    outcome = Ai::PdfReading::Outcome.new(value: {}, way: :ocr, route:, checks: Ai::PdfReading::Accepted.new(true), attempts: [])

    import.remember_reading!(outcome, tuned_model: "qwen3-8b")

    assert_equal "ocr", PdfImport.last_passing_way(account: import.account, model: "qwen3-8b")
    assert_nil PdfImport.last_passing_way(account: import.account, model: "another-model")
    assert_nil PdfImport.last_passing_way(account: nil, model: "qwen3-8b")
    assert_raises(ArgumentError) { PdfImport.last_passing_way(model: "qwen3-8b") }
  end

  private
    def photo_file = @photo_file ||= DocumentFile.new(@photo, content_type: "image/jpeg", filename: "receipt.jpg")

    def reading(file, max_pages: ReadReceipt::MAX_PAGES)
      Ai::PdfReading.new(file:, family: @family, user: @user, feature: :read_receipt, max_pages:)
    end

    def with_receipt_row(&block)
      stub_const(Ai::Routes, :MATRIX, Ai::Routes::MATRIX.merge(read_receipt: ROW)) do
        @family.consent_ai!(:read_receipt, by: nil)
        stub_const(Ai::Requesters, :CLASSES, Ai::Requesters::CLASSES.merge(read_receipt: Requester.name), &block)
      end
    end

    # Two pages that render as images, without pdftoppm.
    def two_page_pdf
      DocumentFile::PageImages.stubs(:render).with(anything, pages: [ 1 ]).returns([ "png" ])
      DocumentFile::PageImages.stubs(:render).with(anything, pages: [ 2 ]).returns([ "png" ])
      DocumentFile.new("%PDF").tap { _1.stubs(:page_count).returns(2) }
    end

    def documents_model
      endpoint = Ai::Config::Endpoint.new(name: :documents, protocol: :compatible, base_url: "http://documents.local:8080/v1", location: :local)
      Ai::Config::Model.new(endpoint:, name: "doc-reader", capabilities: %i[structured_output documents], context_window: 32_000)
    end

    def text_model = AiTestHelper.test_config.models.find { _1.name == "qwen3-8b" }

    def vision_model
      endpoint = Ai::Config::Endpoint.new(name: :vision, protocol: :compatible, base_url: "http://vision.local:8080/v1", location: :local)
      Ai::Config::Model.new(endpoint:, name: "qwen3-vl", capabilities: %i[structured_output vision], context_window: 32_000)
    end

    def ocr_model
      endpoint = Ai::Config::Endpoint.new(name: :ocr, protocol: :compatible, base_url: "http://ocr.local:8080/v1", location: :local)
      Ai::Config::Model.new(endpoint:, name: "unlimited-ocr-2", capabilities: %i[ocr vision], ocr_prompt: "unlimited_ocr_2")
    end

    def with_reading_routes(*models, &block)
      names = models.map { "#{_1.endpoint.name}/#{_1.name}" }
      Ai::Config.with(AiTestHelper.build_ai_config(models, { extract_pdf: names }), &block)
    end
end
