require "test_helper"
require Rails.root.join("lib/tasks/receipt_scan_evaluation")

class ReceiptScanEvaluationTest < ActiveSupport::TestCase
  ai_capsule!

  setup do
    # The receipts are dated November 2026; the date checks are against the family's day.
    travel_to Time.zone.local(2026, 11, 15, 12)
    @family = families(:dylan_family)
    @user = users(:family_admin)
    use_ai_routes
    @dir = Pathname(Dir.mktmpdir("receipt_eval"))
    write_pair("a", merchant: "Corner Grocer", date: "2026-11-14", total: "50.00", currency: "USD")
    write_pair("b", merchant: "Biedronka", date: "2026-11-10", total: "12.99", currency: "PLN", nip: "5260250274")
  end

  teardown do
    FileUtils.rm_rf(@dir)
  end

  test "scores each field against the expected values" do
    answers = [
      receipt_ai_answer(merchant: "CORNER GROCER LTD", date: "2026-11-14", total: 50.0, currency: "USD"),
      receipt_ai_answer(merchant: "Lidl", date: "2026-11-11", total: 12.99, currency: "PLN", nip: "5260250274", line_items: [])
    ]
    stub_ai(:scan_receipt) { answers.shift }

    report = evaluate

    assert_equal 2, report["count"]
    assert_equal({ "merchant" => 0.5, "date" => 0.5, "total" => 1.0, "currency" => 1.0, "nip" => 1.0 }, report["accuracy"])
    assert_equal %w[a b], report["results"].map { _1["name"] }
    assert_equal %w[images images], report["results"].map { _1["read_with"] }
    assert report["flag_rate"].between?(0, 1)
    assert report["mean_latency_seconds"] >= 0
    assert_equal report, JSON.parse(File.read(@dir.join("report.json")))
  end

  test "an expected total written with a decimal comma is compared as a number" do
    write_pair("a", total: "50,00", currency: "USD")
    FileUtils.rm(@dir.join("b.jpg"))
    stub_ai(:scan_receipt, returns: receipt_ai_answer(total: 50.0))

    assert_equal 1.0, evaluate["accuracy"]["total"]
  end

  test "a receipt named report stops the run before its expected values are overwritten" do
    write_pair("report", merchant: "Corner Grocer", date: "2026-11-14", total: "50.00", currency: "USD")
    expected = @dir.join("report.json").read
    requests = stub_ai(:scan_receipt, returns: receipt_ai_answer)

    assert_raises(ArgumentError) { evaluate }
    assert_equal expected, @dir.join("report.json").read
    assert_empty requests
  end

  test "a receipt named Report stops the run too, since report.json may be the same file" do
    write_pair("Report", total: "50.00", currency: "USD")

    assert_raises(ArgumentError) { evaluate }
  end

  test "an expected currency written in lower case is checked as the code" do
    write_pair("a", total: "50.00", currency: "usd")
    FileUtils.rm(@dir.join("b.jpg"))
    stub_ai(:scan_receipt, returns: receipt_ai_answer(total: 50.0, currency: "USD"))

    assert_not_includes evaluate["results"].first["flags"], "currency_mismatch"
  end

  test "counts a failed extraction as wrong on every field, and as needing review" do
    stub_ai(:scan_receipt, raises: Ai::Error::InvalidOutput.new("boom"))

    report = evaluate

    assert_equal 0.0, report["accuracy"]["total"]
    assert report["results"].first["error"].present?
    assert_equal 1.0, report["flag_rate"]
  end

  test "a receipt expected in no currency isn't flagged for a currency mismatch" do
    write_pair("a", total: "50.00")
    FileUtils.rm(@dir.join("b.jpg"))
    stub_ai(:scan_receipt, returns: receipt_ai_answer(total: 50.0, currency: "EUR", date: "2026-11-14"))

    assert_not_includes evaluate["results"].first["flags"], "currency_mismatch"
  end

  test "a field no receipt expected is left out of the accuracy, not reported as failed" do
    FileUtils.rm(@dir.join("b.jpg"))
    stub_ai(:scan_receipt, returns: receipt_ai_answer(merchant: "Lidl", date: "2026-11-14", total: 50.0, currency: "USD"))

    report = evaluate

    assert_equal({ "merchant" => 0.0, "date" => 1.0, "total" => 1.0, "currency" => 1.0 }, report["accuracy"])
  end

  test "a reading with a page left unread is flagged as an upload is" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])   # reads text only, no OCR
    DocumentFile::TextLayer.stubs(:pages).returns([ "CORNER GROCER\nSUMA 50.00", "" ])   # page 2 is a scan
    DocumentFile::PageImages.stubs(:page_count).returns(2)
    FileUtils.rm(@dir.glob("*"))
    FileUtils.cp(file_fixture("receipts/receipt.pdf"), @dir.join("a.pdf"))
    File.write(@dir.join("a.json"), { total: "50.00", currency: "USD" }.to_json)
    ReceiptScan.stubs(:extraction_available?).returns(true)
    stub_ai(:scan_receipt, returns: receipt_ai_answer(total: 50.0, currency: "USD", date: "2026-11-14", line_items: []))

    assert_equal [ "incomplete_reading" ], evaluate["results"].first["flags"]
  end

  test "a total is flagged and scored as an upload stores it, to the currency's decimals" do
    write_pair("a", total: "12.99", currency: "USD")
    FileUtils.rm(@dir.join("b.jpg"))
    stub_ai(:scan_receipt, returns: receipt_ai_answer(total: 12.994, currency: "USD", date: "2026-11-14",
                                                      line_items: [ { name: "Cheese", quantity: 1, amount: 12.98, discount: 0, category_name: nil } ]))

    result = evaluate["results"].first

    assert_empty result["flags"]
    assert_equal true, result["scores"]["total"]
  end

  test "a file that isn't a receipt is counted as wrong rather than stopping the run" do
    File.write(@dir.join("c.png"), "not an image")
    File.write(@dir.join("c.json"), { total: "1.00" }.to_json)
    stub_ai(:scan_receipt, returns: receipt_ai_answer)

    report = evaluate

    assert_equal 3, report["count"]
    assert_equal({ "total" => false }, report["results"].last["scores"])
  end

  test "a failed extraction counts against the nip it was expected to read" do
    answers = [ receipt_ai_answer(currency: "USD") ]
    stub_ai(:scan_receipt) { answers.shift || raise(Ai::Error::InvalidOutput, "boom") }
    write_pair("a", merchant: "Corner Grocer", date: "2026-11-14", total: "50.00", currency: "USD", nip: "5260250274")
    FileUtils.rm(@dir.join("b.jpg"))
    write_pair("c", total: "12.99", currency: "PLN", nip: "5260250274")

    report = evaluate

    assert_equal 0.0, report["accuracy"]["nip"]
    assert_equal false, report["results"].last["scores"]["nip"]
  end

  test "stops when no routed model can read a receipt photo" do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])

    assert_raises(ArgumentError) { evaluate }
  end

  private
    def evaluate = ReceiptScanEvaluation.new(dir: @dir, family: @family, user: @user).run

    def write_pair(name, **expected)
      FileUtils.cp(file_fixture("receipts/rotated.jpg"), @dir.join("#{name}.jpg"))
      File.write(@dir.join("#{name}.json"), expected.to_json)
    end
end
