# One uploaded document's bytes, a PDF or a photo, and what can be read from them without AI:
# its page count, its text layer, and its pages as images. A PDF's pages are rendered by the
# hardened pdftoppm (DocumentFile::PageImages); a photo is one page, cleaned before anything
# sends it (DocumentFile::ImageCleaner).
class DocumentFile
  # `code` is what the admin's AI status shows (#3275): :missing_binary, :timeout, :failed,
  # :too_large, :unreadable, :blank_page, or :unsupported for a file that's neither a PDF nor an
  # image Sure takes, or whose bytes aren't what it claims to be.
  class Error < StandardError
    attr_reader :code

    def initialize(message, code:)
      @code = code
      super(message)
    end
  end

  # A page as an image: a PDF's page as a PNG, or a photo as a JPEG.
  Page = Data.define(:number, :data, :content_type) do
    def filename = "page-#{number}.#{content_type == "image/png" ? "png" : "jpg"}"
  end

  PDF = "application/pdf".freeze
  # Types that say nothing about the file: mobile image pickers upload photos without one.
  GENERIC_CONTENT_TYPES = [ "", "application/octet-stream", "binary/octet-stream" ].freeze

  attr_reader :data, :content_type, :filename

  def initialize(data, content_type: PDF, filename: "document.pdf")
    @data, @filename = data.to_s, filename.to_s
    @content_type = resolve_content_type(content_type.to_s.downcase)
  end

  def pdf? = content_type == PDF
  def image? = ImageCleaner.accepts?(content_type)
  def bytesize = data.bytesize

  # A photo is one page. Raises Error for a PDF that can't be opened.
  def page_count
    @page_count ||=
      if pdf? then PageImages.page_count(data)
      elsif image? then 1
      else raise unsupported
      end
  end

  def over_pages?(max) = max.present? && page_count > max

  # The text layer, page by page ("" for a page without one). A photo has none, and nor does a
  # PDF the reader can't open.
  def text_pages
    return [] unless pdf?

    @text_pages ||= TextLayer.pages(data)
  rescue StandardError => error
    Rails.logger.warn("[DocumentFile] no text layer: #{error.class}: #{error.message}")
    @text_pages = []
  end

  def text_layer? = text_pages.any? { _1.strip.present? }

  # The pages as images, in page order (every page by default). A PDF's are rendered for the
  # pages asked for only; a photo's one page is its cleaned copy.
  def page_images(pages: nil)
    numbers = (pages.nil? ? (1..page_count) : Array(pages)).to_a.uniq.sort
    if pdf?
      PageImages.render(data, pages: numbers).zip(numbers).map { |png, number| Page.new(number:, data: png, content_type: "image/png") }
    elsif numbers == [ 1 ]
      [ Page.new(number: 1, data: clean_image, content_type: ImageCleaner::CONTENT_TYPE) ]
    else
      raise Error.new("no pages #{numbers.inspect} in a photo", code: image? ? :unreadable : :unsupported)
    end
  end

  # The photo upright, resized and without its metadata (GPS location included), as a JPEG.
  def clean_image
    raise unsupported unless image?

    @clean_image ||= ImageCleaner.call(data, content_type:)
  end

  private
    def unsupported = Error.new("not a PDF or an image Sure takes: #{content_type.presence || "unknown"}", code: :unsupported)

    # The loader check in ImageCleaner still decides whether the bytes are what they claim.
    def resolve_content_type(declared)
      return declared unless declared.in?(GENERIC_CONTENT_TYPES)

      Marcel::MimeType.for(StringIO.new(data), name: filename).to_s.downcase
    end
end
