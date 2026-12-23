# What every generation that reads an uploaded document shares (Ai::PdfReading): it reads
# Ai::PdfReading::Unit items, batched by cost, and sends each batch as text, page images or the
# PDF itself. Each generation declares its own feature.
module Ai::PdfReading::Pages
  extend ActiveSupport::Concern

  # Schema fields generations allow the model to leave empty.
  NULLABLE_STRING = { type: %w[string null] }.freeze
  NULLABLE_NUMBER = { type: %w[number null] }.freeze

  included do
    batch :units
  end

  attr_reader :file

  # units: Ai::PdfReading::Unit, all one way; file: the DocumentFile they come from. document_units:
  # every unit of the document, when `units` is only what's left of it (Ai::PdfReading#read's
  # lookahead), so the label never calls a part the whole document and its count the statement's.
  # all_pages: false when some page isn't among document_units (a blank text page that may be a
  # scan, or one OCR couldn't read), so even all the units are not the whole document.
  def initialize(units:, file:, family:, user: nil, document_units: units, all_pages: true)
    super(family:, user:)
    @units, @file, @document_units, @all_pages = units, file, document_units, all_pages
  end

  def arguments = { units: @units, file: @file, document_units: @document_units, all_pages: @all_pages }

  def way = items.first&.way

  def item_cost(unit) = unit.cost

  def needs = { images: %i[vision], pdf: %i[documents] }.fetch(way, [])

  def prompt_locals
    texts = items.select(&:text?)
    { text: texts.any? ? texts.map { "--- Page #{_1.first_page} ---\n#{_1.text}" }.join("\n\n") : nil, page_label: }
  end

  # Pages are turned into images here, for this batch only: a PDF's by the hardened pdftoppm, a
  # photo as its cleaned copy (DocumentFile#page_images).
  def attachments
    case way
    when :pdf then [ Ai::Attachment.pdf(file.data, filename: file.filename) ]
    when :images
      # A batch can hold pages that aren't contiguous (2 and 4): pass the exact numbers, so a
      # page between two of the batch's is never rendered or can fail it (a page too large, say).
      wanted = items.flat_map { (_1.first_page.._1.last_page).to_a }.uniq.sort
      file.page_images(pages: wanted).map { Ai::Attachment.page(_1) }
    else []
    end
  end

  private
    def page_label
      first, last = items.first&.first_page, items.last&.last_page
      pages = first == last ? "page #{first}" : "pages #{first}-#{last}"
      return "#{pages}, the whole document" if @all_pages && items.size == @document_units.size

      # The total is only known when every page is among the units.
      total = " of #{@document_units.filter_map(&:last_page).max}" if @all_pages
      "#{pages}#{total}, part of the document"
    end
end
