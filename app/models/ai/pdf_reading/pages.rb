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

  # units: Ai::PdfReading::Unit, all one way; file: the DocumentFile they come from.
  def initialize(units:, file:, family:, user: nil)
    super(family:, user:)
    @units, @file = units, file
    # The whole document, kept when a batch's copy holds only its slice: the label tells the
    # model whether it sees all of it, so it doesn't report a part as the statement's total.
    @unit_count, @document_pages = units.size, units.filter_map(&:last_page).max
  end

  def arguments = { units: @units, file: @file }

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
      items.size == @unit_count ? "#{pages}, the whole document" : "#{pages} of #{@document_pages}, part of the document"
    end
end
