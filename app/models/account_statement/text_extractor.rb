class AccountStatement
  # Reads a stored statement's text, page by page, for get_document_text: a tool client can't
  # reach the file itself, which Active Storage serves only to a signed-in browser.
  #
  # PDFs are read through DocumentFile::TextLayer, with no AI call. A scan has no text, which is
  # reported with the way PDF import could read it on this install (images, OCR or nothing), so
  # an assistant doesn't hunt for figures that were never extracted.
  class TextExtractor
    # Besides CSV, which AccountStatement#csv? decides.
    TEXT_CONTENT_TYPES = %w[text/plain application/json text/markdown].freeze

    # A text file has no pages, so it's cut into pages of this size, to keep within
    # get_document_text's budget per call.
    TEXT_PAGE_CHARS = 3_000

    Result = Data.define(:pages, :page_count, :extractable, :note)

    def initialize(statement, user: nil)
      @statement = statement
      @user = user
    end

    def extract
      return unsupported("The file is no longer attached.") unless @statement.original_file.attached?

      content = @statement.original_file.download

      if @statement.pdf?
        extract_pdf(content)
      elsif @statement.csv? || TEXT_CONTENT_TYPES.include?(@statement.content_type)
        pages = paginate_text(encode(content))
        Result.new(pages: pages, page_count: pages.size, extractable: true, note: nil)
      else
        unsupported("Text extraction supports PDF and plain-text files. This file is #{@statement.content_type}.")
      end
    end

    private
      def extract_pdf(content)
        pages = DocumentFile::TextLayer.pages(content).map { |text| encode(text) }

        if pages.all? { DocumentFile::TextLayer.blank?(_1) }
          return Result.new(
            pages: [],
            page_count: pages.size,
            extractable: false,
            note: "The PDF has #{pages.size} page(s) but contains no extractable text layer, which means it is " \
                  "a scan, so its contents cannot be read here. #{scan_hint(content)}"
          )
        end

        Result.new(pages: pages, page_count: pages.size, extractable: true, note: nil)
      rescue PDF::Reader::MalformedPDFError, PDF::Reader::UnsupportedFeatureError => e
        unsupported("The PDF could not be parsed (#{e.class.name.demodulize}).")
      end

      # What PDF import's "Read as" can do with this scan for this family and user: a way whose
      # routes are set up but can't take this file (too large for inline PDF), or that needs the
      # page renderer when it isn't installed, isn't suggested.
      def scan_hint(content)
        reasons = begin
          Ai::PdfReading.new(file: DocumentFile.new(content, filename: @statement.filename), family: @statement.family, user: @user).ways
        rescue Ai::Error::Unavailable
          {}
        end
        rendered = DocumentFile::PageImages.executable.present?
        way = %i[pdf images ocr].find { reasons.key?(_1) && reasons[_1].nil? && (_1 == :pdf || rendered) }
        if way
          "Importing it as a statement with \"Read as\" set to #{{ pdf: "PDF", images: "Images", ocr: "OCR" }.fetch(way)} can read the " \
            "scanned pages; suggest that, or ask the user for the figures. Don't guess."
        elsif reasons[:pdf] == :too_large
          "It is too large for the model set up here to read as a scan; a smaller PDF (fewer pages) may work. " \
            "Otherwise ask the user for the figures directly rather than guessing."
        else
          "No model set up on this install can read scanned pages. Ask the user for the figures directly rather than guessing."
        end
      end

      def paginate_text(text)
        return [ "" ] if text.empty?

        (0...text.length).step(TEXT_PAGE_CHARS).map { |offset| text[offset, TEXT_PAGE_CHARS] }
      end

      def encode(text)
        text.to_s.encode("UTF-8", invalid: :replace, undef: :replace).strip
      end

      def unsupported(note)
        Result.new(pages: [], page_count: 0, extractable: false, note: note)
      end
  end
end
