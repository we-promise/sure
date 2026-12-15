# Measures receipt extraction against a folder of receipts whose correct values are known, so a
# model or prompt change can be judged on real receipts before it ships. Each receipt is read as
# an upload is (Ai::PdfReading, Auto from the first way), and the report says which way answered. The folder holds
# NAME.jpg|png|webp|heic|pdf next to NAME.json with the expected merchant, date, total, currency
# and optionally nip. Never commit such a folder: receipts carry personal data.
class ReceiptScan::Evaluation
  FIELDS = %w[merchant date total currency nip].freeze
  CONTENT_TYPES = {
    ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".png" => "image/png", ".webp" => "image/webp",
    ".heic" => "image/heic", ".heif" => "image/heif", ".pdf" => "application/pdf"
  }.freeze

  ExpectedAccount = Struct.new(:currency)

  # user: the member whose AI switch the receipts are read under, as an upload would be.
  def initialize(dir:, family:, user:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
    @dir = Pathname(dir)
    @family = family
    @user = user
    @clock = clock
  end

  REPORT = "report".freeze

  def run
    raise ArgumentError, "No AI model that can read a receipt photo is routed for receipts" unless ReceiptScan.extraction_available?(family:, user:)
    # The report is written to report.json, which would overwrite that receipt's expected values.
    raise ArgumentError, "Rename the receipt called #{REPORT}: the report is written to #{REPORT}.json" if receipts.any? { _1.first.casecmp?(REPORT) }

    results = receipts.map { |name, path, expected| evaluate(name, path, expected) }
    report = {
      "count" => results.size,
      # Fields no receipt expected aren't graded, so they're left out rather than shown as 0%.
      "accuracy" => FIELDS.index_with { |field| accuracy(results, field) }.compact,
      # Receipts an upload would leave for the user: flagged, or not read at all.
      "flag_rate" => ratio(results.count { _1["flags"].any? || _1["error"] }, results.size),
      "mean_latency_seconds" => results.empty? ? 0.0 : (results.sum { _1["latency_seconds"] } / results.size).round(2),
      "results" => results
    }
    File.write(dir.join("#{REPORT}.json"), JSON.pretty_generate(report))
    report
  end

  private
    attr_reader :dir, :family, :user, :clock

    def receipts
      dir.children.sort.filter_map do |path|
        next unless CONTENT_TYPES.key?(path.extname.downcase)

        expected_path = path.sub_ext(".json")
        next unless expected_path.exist?

        [ path.basename(path.extname).to_s, path, JSON.parse(expected_path.read) ]
      end
    end

    def evaluate(name, path, expected)
      started = clock.call
      outcome = error = nil
      begin
        file = DocumentFile.new(File.binread(path), content_type: CONTENT_TYPES.fetch(path.extname.downcase), filename: path.basename.to_s)
        reading = Ai::PdfReading.new(file:, family:, user:, feature: :scan_receipt, max_pages: Ai::Generations::ScanReceipt::MAX_PAGES)
        # The lane an upload's job reads in. Run from evals:receipts, outside a job.
        outcome = Ai::Sequencer.with_lane(:prompt) do
          reading.answer(Ai::Generations::ScanReceipt, category_names: family.categories.pluck(:name),
                                                       accept: ->(value) { ReceiptScan::Processor.acceptable?(value, account: expected_account(expected, value), today:) })
        end
      rescue Ai::Error::Base, DocumentFile::Error => e
        error = e
      end
      latency = (clock.call - started).round(2)

      if error
        # Wrong on every field it was expected to read.
        scores = FIELDS.select { expected[_1].present? }.index_with(false)
        message = error.is_a?(Ai::Error::Unavailable) ? error.reason.to_s : error.message
        return { "name" => name, "error" => message, "scores" => scores, "flags" => [], "latency_seconds" => latency }
      end

      # The total as an upload stores it, which is what it is flagged and scored on.
      account = expected_account(expected, outcome.value)
      extraction = ReceiptScan::Processor.with_stored_total(ReceiptScan::Extraction.from_ai(outcome.value), account:)
      flags = ReceiptScan::Validator.new(extraction, account:, today:).problems.map { _1["reason"] }
      # As an upload flags it: no way of reading passed, and no blocking problem explains why.
      flags << "incomplete_reading" if (flags & ReceiptScan::Processor::BLOCKING_PROBLEMS).empty? && outcome.passed? == false
      { "name" => name, "read_with" => outcome.way.to_s, "model" => outcome.model, "scores" => scores(extraction, expected),
        "flags" => flags, "latency_seconds" => latency }
    end

    # The account an upload would have gone to, for the currency checks. A receipt expected in no
    # particular currency is read as going to an account in the currency read (or the family's,
    # when that is unknown), so it isn't flagged for a mismatch nobody expected.
    def today = family.local_date

    def expected_account(expected, value)
      read = ReceiptScan::Extraction.from_ai(value).currency
      ExpectedAccount.new(expected["currency"].to_s.upcase.presence || (read if ReceiptScan.known_currency?(read)) || family.currency)
    end

    def scores(extraction, expected)
      FIELDS.each_with_object({}) do |field, scores|
        next if expected[field].blank?

        scores[field] = correct?(field, extraction, expected[field])
      end
    end

    def correct?(field, extraction, expected)
      case field
      when "merchant" then extraction.merchant.to_s.downcase.include?(expected.to_s.downcase)
      when "date" then extraction.date&.iso8601 == expected.to_s
      when "total" then extraction.total.present? && extraction.total == ReceiptScan::Extraction.decimal(expected)
      when "currency" then extraction.currency == expected.to_s.upcase
      when "nip" then extraction.nip.to_s == expected.to_s.gsub(/\D/, "")
      end
    end

    # Share of receipts with an expected value for the field that got it right; a failed
    # extraction counts as wrong. nil when no receipt expected a value for it.
    def accuracy(results, field)
      graded = results.select { _1["scores"].key?(field) }
      ratio(graded.count { _1["scores"][field] }, graded.size) if graded.any?
    end

    def ratio(numerator, denominator)
      denominator.zero? ? 0.0 : (numerator.to_f / denominator).round(4)
    end
end
