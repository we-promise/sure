# The text of each page of a PDF, in order. Callers decide how to join the
# pages and how to handle a PDF the reader cannot open; errors propagate.
module DocumentFile::TextLayer
  # Whitespace, NUL and format characters (zero-width space, word joiner, BOM). `blank?` counts
  # the last two as text, and some scans carry a layer made of nothing else.
  NOTHING_VISIBLE = /\A[[:space:]\p{Cf}\0]*\z/

  def self.blank?(text) = text.match?(NOTHING_VISIBLE)

  def self.pages(content, max_pages: nil)
    pages = PDF::Reader.new(StringIO.new(content.to_s)).pages
    pages = pages.first(max_pages) if max_pages
    pages.map(&:text)
  end

  # The text of the last page, or nil when the PDF has no more than `after`
  # pages. Only that page is read.
  def self.last_page(content, after: 0)
    pages = PDF::Reader.new(StringIO.new(content.to_s)).pages
    pages.last.text if pages.size > after
  end
end
