require "test_helper"

class Ai::Generations::ScanReceiptTest < ActiveSupport::TestCase
  ai_capsule!

  CATEGORIES = [ "Food & Drink", "Household" ].freeze

  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
    use_ai_routes
  end

  test "a category name is matched to the family's spelling, and an unknown one is dropped" do
    value = generation.coerce(receipt_ai_answer(line_items: [
      { name: "Cheese", quantity: 1, amount: 30.0, discount: 0, category_name: "food & drink" },
      { name: "Soap", quantity: 1, amount: 20.0, discount: 0, category_name: "Cleaning" }
    ]).deep_stringify_keys)

    assert_equal [ "Food & Drink", nil ], value[:line_items].map { _1[:category_name] }
  end

  test "a photo is read as its cleaned image by a model that reads images" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    requests = stub_ai(:scan_receipt, returns: receipt_ai_answer)

    outcome = reading(photo).answer(Ai::Generations::ScanReceipt, category_names: CATEGORIES)

    assert_equal [ :images, "gpt-4.1-mini" ], [ outcome.way, outcome.model ]
    assert_equal [ "image/jpeg" ], requests.sole.attachments.map(&:content_type)
    assert_match "Food & Drink, Household", requests.sole.input
  end

  test "with no model that reads images, an OCR route's transcription is read as text" do
    ocr = Ai::Config::Model.new(endpoint: Ai::Config::Endpoint.new(name: :ocr, protocol: :compatible, base_url: "http://ocr.local:8080/v1", location: :local),
                                name: "unlimited-ocr-2", capabilities: %i[ocr vision], ocr_prompt: "unlimited_ocr_2")
    text_model = AiTestHelper.test_config.models.find { _1.name == "qwen3-8b" }
    requests = stub_ai(:scan_receipt) do |request|
      next "CORNER GROCER\nSUMA PLN 50.00" if request.is_a?(Ai::Transport::Base::OcrRequest)

      receipt_ai_answer
    end

    outcome = Ai::Config.with(AiTestHelper.build_ai_config([ text_model, ocr ], { extract_pdf: %w[gpu/qwen3-8b ocr/unlimited-ocr-2] })) do
      reading(photo).answer(Ai::Generations::ScanReceipt, category_names: CATEGORIES)
    end

    assert_equal :ocr, outcome.way
    assert_match "SUMA PLN 50.00", requests.last.input
    assert_empty requests.last.attachments
  end

  test "with neither, the photo is left unread and nothing is sent" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    requests = stub_ai(:scan_receipt, returns: receipt_ai_answer)

    error = assert_raises(Ai::Error::Unavailable) { reading(photo).answer(Ai::Generations::ScanReceipt, category_names: CATEGORIES) }

    assert_equal :needs_vision, error.reason
    assert_empty requests
  end

  test "a receipt read in parts keeps every line in page order and the total printed last" do
    first = receipt_ai_answer(total: nil, payment_method: "unknown", line_items: [ { name: "Cheese", quantity: 1, amount: 30.0, discount: 0, category_name: nil } ])
    second = receipt_ai_answer(merchant: nil, total: 50.0, line_items: [ { name: "Soap", quantity: 1, amount: 20.0, discount: 0, category_name: nil } ])

    merged = generation.merge_values([ first, second ])

    assert_equal [ "Corner Grocer", 50.0, "card" ], merged.values_at(:merchant, :total, :payment_method)
    assert_equal %w[Cheese Soap], merged[:line_items].map { _1[:name] }
  end

  test "a page without the receipt's header doesn't hide what a later page shows" do
    first = receipt_ai_answer(document_kind: "other", payment_method: "cash", line_items: [])
    second = receipt_ai_answer(document_kind: "receipt", payment_method: "card", line_items: [])

    merged = generation.merge_values([ first, second ])

    assert_equal [ "receipt", "card" ], merged.values_at(:document_kind, :payment_method)
  end

  test "a category name matches exactly first, then ignoring case and spaces" do
    names = [ "Food & Drink", "Food ", "food", "Household" ]
    match = Ai::Generations::ScanReceipt.new(units: [], file: photo, category_names: names, family: @family).matchers[:category_name]

    assert_equal "food", match.call("food")
    assert_equal "Household", match.call(" household ")
    assert_nil match.call("Garden")
  end

  test "a category name that folds to several of the family's prefers the same case, then the shortest" do
    names = [ "Food ", "food" ]
    match = Ai::Generations::ScanReceipt.new(units: [], file: photo, category_names: names, family: @family).matchers[:category_name]

    assert_equal "Food ", match.call(" Food"), "the same letters, with a stray space"
    assert_equal "food", match.call("FOOD"), "neither has the case: the shorter wins"
  end

  private
    def generation
      Ai::Generations::ScanReceipt.new(units: [], file: photo, category_names: CATEGORIES, family: @family, user: @user)
    end

    def photo = @photo ||= DocumentFile.new(file_fixture("receipts/rotated.jpg").binread, content_type: "image/jpeg", filename: "receipt.jpg")

    def reading(file)
      Ai::PdfReading.new(file:, family: @family, user: @user, feature: :scan_receipt, max_pages: Ai::Generations::ScanReceipt::MAX_PAGES)
    end
end
