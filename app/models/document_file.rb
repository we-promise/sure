# An uploaded document's file handling, with no AI in it: a PDF's pages as images
# (DocumentFile::PageImages) and its text layer (DocumentFile::TextLayer).
class DocumentFile
  # `code` is what the admin's AI status shows (#3275): :missing_binary, :timeout, :failed,
  # :too_large, :unreadable or :blank_page.
  class Error < StandardError
    attr_reader :code

    def initialize(message, code:)
      @code = code
      super(message)
    end
  end
end
