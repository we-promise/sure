# What a photographed or uploaded receipt, bill or invoice says: the seller, date, total and
# payment method, the VAT lines and the line items, each assigned to one of the family's own
# categories so the receipt can be split without a second call.
#
# It reads one file through Ai::PdfReading, as PDF import does: the PDF itself, its text layer,
# its page images or the cleaned photo, or an OCR transcription, whichever way Auto reaches.
class Ai::Generations::ScanReceipt < Ai::Generation
  include Ai::PdfReading::Pages

  feature :scan_receipt
  prompt "scan_receipt"
  schema_name "receipt"

  DOCUMENT_KINDS = %w[receipt invoice other].freeze
  PAYMENT_METHODS = %w[card cash mixed unknown].freeze
  # Pages read at most: a receipt or an invoice, not a statement.
  MAX_PAGES = 5

  DATE = { type: %w[string null], description: "YYYY-MM-DD" }.freeze

  # category_names: the family's, which the line items are assigned to.
  def initialize(category_names:, **reading)
    super(**reading)
    @category_names = category_names
  end

  def arguments = super.merge(category_names: @category_names)

  def prompt_locals = super.merge(category_names: @category_names)

  # The family's spelling of a category the model named: the exact name, else one that matches
  # ignoring case and surrounding spaces. When several do (names that differ only by case or a
  # stray space), the one matching the case wins, then the shortest; nil when none matches.
  def self.category_name_for(name, names)
    return name if names.include?(name)

    wanted = name.to_s.strip
    names.select { _1.strip.casecmp?(wanted) }.min_by { [ _1.strip == wanted ? 0 : 1, _1.length, _1 ] }
  end

  def matchers = { category_name: ->(name) { self.class.category_name_for(name, @category_names) } }

  # A receipt split across batches (a model that takes fewer pages at a time): the line items and
  # VAT lines in page order, and each other field from the first batch that read it. The total and
  # the payment method are printed at the end, so they come from the last batch that read them,
  # and a page without the header ("other") doesn't hide what a later page shows.
  def merge_values(values)
    raise Ai::Error::InvalidOutput, "no part of the receipt was answered" if values.empty?
    return values.first if values.one?

    first = ->(key) { values.lazy.map { _1[key] }.find(&:present?) }
    merged = schema[:required].index_with { |key| first.call(key.to_sym) }.symbolize_keys
    merged.merge(
      total: values.reverse.lazy.map { _1[:total] }.find(&:present?),
      document_kind: values.lazy.map { _1[:document_kind] }.find { _1.present? && _1 != "other" } || "other",
      payment_method: values.reverse.lazy.map { _1[:payment_method] }.find { _1.present? && _1 != "unknown" } || "unknown",
      vat_breakdown: values.flat_map { Array(_1[:vat_breakdown]) },
      line_items: values.flat_map { Array(_1[:line_items]) }
    )
  end

  def schema
    {
      type: "object",
      properties: {
        document_kind: { type: "string", enum: DOCUMENT_KINDS },
        merchant: NULLABLE_STRING,
        nip: NULLABLE_STRING.merge(description: "The seller's tax id (NIP), digits only"),
        date: DATE.merge(description: "Sale date (receipt) or issue date (invoice), YYYY-MM-DD"),
        due_date: DATE.merge(description: "Payment due date on invoices and bills, YYYY-MM-DD"),
        total: NULLABLE_NUMBER.merge(description: "The amount paid, e.g. the SUMA PLN line"),
        currency: NULLABLE_STRING.merge(description: "ISO 4217 code"),
        payment_method: { type: "string", enum: PAYMENT_METHODS },
        vat_breakdown: {
          type: "array",
          items: {
            type: "object",
            properties: { letter: NULLABLE_STRING, rate: NULLABLE_NUMBER, net: NULLABLE_NUMBER, vat: NULLABLE_NUMBER, gross: NULLABLE_NUMBER },
            required: %w[letter rate net vat gross],
            additionalProperties: false
          }
        },
        line_items: {
          type: "array",
          items: {
            type: "object",
            properties: {
              name: { type: "string" },
              quantity: NULLABLE_NUMBER,
              amount: NULLABLE_NUMBER.merge(description: "The line total before the line's discount"),
              discount: NULLABLE_NUMBER.merge(description: "The discount on this line (RABAT) as a positive number, 0 when none"),
              category_name: { type: %w[string null], enum: [ *@category_names, nil ] }
            },
            required: %w[name quantity amount discount category_name],
            additionalProperties: false
          }
        }
      },
      required: %w[document_kind merchant nip date due_date total currency payment_method vat_breakdown line_items],
      additionalProperties: false
    }
  end
end
