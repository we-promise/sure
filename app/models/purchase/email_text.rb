# A forwarded order email as plain text for the extraction model, with the original sender, date
# and subject on top, so the model reads the order date rather than the forwarding's.
class Purchase::EmailText
  MAX_CHARS = 40_000

  # original_from_domain: the shop's registrable domain. files: attachments that may be the
  # purchase's receipt or invoice.
  Result = Data.define(:text, :truncated, :input_chars, :original_from_domain, :files)

  FILE_CONTENT_TYPES = (DocumentFile::ImageCleaner::LOADERS.keys + [ DocumentFile::PDF ]).freeze
  # Smaller images are logos and icons from signatures and HTML layouts. PDFs have no minimum:
  # a shop's e-receipt can be a few kilobytes.
  MIN_IMAGE_BYTES = 20.kilobytes
  MAX_FILE_BYTES = 10.megabytes
  MAX_FILES = 5
  # All of an email's files together, kept well inside a request's size once encoded.
  MAX_FILES_BYTES = 20.megabytes

  FORWARD_MARKERS = [
    /-{3,}\s*Forwarded message\s*-{3,}/i,
    /-{3,}\s*Wiadomość przekazana dalej\s*-{3,}/i,
    /-{3,}\s*Original Message\s*-{3,}/i,
    /Begin forwarded message:/i
  ].freeze
  # How far past a forward marker its header lines are looked for.
  FORWARD_BLOCK_CHARS = 2_000
  FORWARDED_HEADERS = {
    "Original-From" => /^\s*(?:From|Od):\s*(.+)$/i,
    "Original-Date" => /^\s*(?:Date|Data|Sent|Wysłano):\s*(.+)$/i,
    "Original-Subject" => /^\s*(?:Subject|Temat):\s*(.+)$/i
  }.freeze
  BLOCK_ELEMENTS = %w[p div br li tr h1 h2 h3 h4 h5 h6 table section article header footer].freeze
  # Attached messages unwrapped: each keeps another copy of what it holds, and an order is rarely
  # forwarded more than twice.
  MAX_NESTED_MESSAGES = 3
  # Far more nesting than a mail app writes; checked before Mail's all_parts walk, whose time
  # grows with the square of the nesting.
  MAX_MIME_DEPTH = 20
  MAX_MIME_PARTS = 500

  TooComplex = Class.new(StandardError)

  # "Allegro <x@powiadomienia.allegro.pl>" -> "allegro.pl"; nil when no address can be read.
  def self.registrable_domain(address)
    host = address.to_s[/[^\s<>"@]+@([a-z0-9.-]+\.[a-z]{2,})/i, 1]
    PublicSuffix.domain(host.downcase) if host
  rescue PublicSuffix::Error
    nil
  end

  # forwarders: the user's sender-route addresses. A message from one that can't be unwrapped is
  # their manual forward, whose From and Date aren't the shop's.
  def initialize(mail, forwarders: [])
    @mail = mail
    @forwarders = forwarders.map { _1.to_s.downcase }
  end

  def call
    message = innermost_message
    body = readable_body(message)
    # A message forwarded inline, even one then forwarded as an attachment, names the shop in its
    # forward block rather than in its own headers.
    headers = inline_forward_headers(body).presence || own_headers(message)
    text = [ header_block(headers), body ].reject(&:blank?).join("\n\n")

    Result.new(
      text: text.first(MAX_CHARS),
      truncated: text.length > MAX_CHARS,
      input_chars: text.length,
      original_from_domain: self.class.registrable_domain(headers["Original-From"]),
      files: receipt_files
    )
  end

  private
    attr_reader :mail, :forwarders

    # An order forwarded as an attachment sits in a message/rfc822 part.
    def innermost_message
      messages.last
    end

    # The email and each message forwarded inside it, outermost first. Each is checked before its
    # parts are searched; the body and files are read from these messages only.
    def messages
      @messages ||= [ bounded(mail) ].tap do |chain|
        while chain.size <= MAX_NESTED_MESSAGES &&
            (part = chain.last.all_parts.find { |candidate| candidate.mime_type == "message/rfc822" })
          chain << bounded(Mail.new(part.body.decoded))
        end
      end
    end

    # Walks the parts a level at a time, stopping at the first level or part past the limits.
    def bounded(message)
      level = [ message ]
      count = 1
      depth = 0
      while (level = level.select(&:multipart?).flat_map(&:parts)).any?
        depth += 1
        count += level.size
        raise TooComplex, "The email nests its parts too deeply or has too many" if depth > MAX_MIME_DEPTH || count > MAX_MIME_PARTS
      end
      message
    end

    # Each file once, attached files before images embedded in the layout, which would otherwise
    # take the slots ahead of an invoice.
    def receipt_files
      seen = Set.new
      parts = messages.flat_map { attached_parts(_1) }.each_with_index.sort_by { |part, index| [ part.inline? ? 1 : 0, index ] }.map(&:first)
      parts.each_with_object([]) do |part, files|
        break files if files.size >= MAX_FILES
        next unless seen.add?(Digest::SHA256.digest(part.body.raw_source.to_s))

        file = receipt_file(part)
        next unless file
        next if files.sum { _1[:data].bytesize } + file[:data].bytesize > MAX_FILES_BYTES

        files << file
      end
    end

    # From the parts bounded has walked. Mail's own attachments list parses every attached message
    # again, with no limit on how deep; the ones read are in messages already.
    def attached_parts(message)
      message.all_parts.select { |part| part.parts.empty? && part.mime_type != "message/rfc822" && part.attachment? }
    end

    # Labels some mail apps use for JPEG photos.
    CONTENT_TYPE_ALIASES = { "image/jpg" => "image/jpeg", "image/pjpeg" => "image/jpeg" }.freeze

    def receipt_file(part)
      content_type = part.mime_type.to_s.downcase
      content_type = CONTENT_TYPE_ALIASES.fetch(content_type, content_type)
      return unless content_type.in?(FILE_CONTENT_TYPES) || content_type.in?(DocumentFile::GENERIC_CONTENT_TYPES)

      data = part.decoded.to_s.b
      return if data.bytesize > MAX_FILE_BYTES
      return if data.bytesize < MIN_IMAGE_BYTES && !data.start_with?("%PDF-")

      file = DocumentFile.new(data, content_type:, filename: part.filename.presence || "attachment")
      if file.pdf?
        # Receipts and invoices run to a page or two; longer PDFs are terms, catalogues or manuals.
        # page_count raises for a PDF that can't be opened, a password-protected one included.
        { data: file.data, content_type: DocumentFile::PDF, filename: file.filename } if file.page_count <= Ai::Generations::ScanReceipt::MAX_PAGES
      elsif file.image?
        { data: file.clean_image, content_type: DocumentFile::ImageCleaner::CONTENT_TYPE, filename: "#{File.basename(file.filename, ".*")}.jpg" }
      end
    rescue DocumentFile::Error
      nil
    end

    def readable_body(message)
      html = message.html_part || (message.mime_type == "text/html" ? message : nil)
      # An empty HTML part next to a written plain-text one leaves the text part to read.
      text = html_to_text(decode(html)) if html
      return text if text.present?

      plain = message.text_part || (message.multipart? ? nil : message)
      plain ? squeeze(decode(plain)) : ""
    end

    def decode(part)
      text = part.decoded.to_s
      text = text.dup.force_encoding(part.charset) if part.charset.present? && text.encoding == Encoding::BINARY
      text.encode("UTF-8", invalid: :replace, undef: :replace, replace: "?")
    rescue ArgumentError, Encoding::ConverterNotFoundError
      part.body.decoded.to_s.dup.force_encoding("UTF-8").scrub("?")
    end

    def html_to_text(html)
      document = Nokogiri::HTML(html)
      document.css("script, style, head, img, noscript").remove
      document.css("td, th").each { |cell| cell.add_next_sibling(Nokogiri::XML::Text.new(" | ", document)) }
      document.css(BLOCK_ELEMENTS.join(", ")).each { |node| node.add_next_sibling(Nokogiri::XML::Text.new("\n", document)) }
      squeeze(document.text.gsub(/ \| \n/, "\n"))
    end

    def squeeze(text)
      text.gsub("\r", "").gsub(/[ \t ]+/, " ").gsub(/ *\n */, "\n").gsub(/\n{3,}/, "\n\n").strip
    end

    def own_headers(message)
      return { "Original-Subject" => message.subject } if forwarders.include?(Array(message.from).first.to_s.downcase)

      {
        "Original-From" => message[:from]&.decoded,
        "Original-Date" => message[:date]&.decoded,
        "Original-Subject" => message.subject
      }
    end

    # The header lines after a "Forwarded message" marker; of several forwards, the innermost one
    # with a sender is the shop's.
    def inline_forward_headers(body)
      ends = FORWARD_MARKERS.flat_map { |pattern| body.to_enum(:scan, pattern).map { Regexp.last_match.end(0) } }
      ends.sort.reverse_each do |offset|
        block = body[offset, FORWARD_BLOCK_CHARS].lines.first(8).join
        headers = FORWARDED_HEADERS.transform_values { |pattern| block[pattern, 1]&.strip }.compact_blank
        return headers if headers["Original-From"]
      end
      {}
    end

    def header_block(headers)
      lines = headers.compact_blank.map { |name, value| "#{name}: #{value}" }
      lines << "Received-Date: #{mail[:date]&.decoded}" if mail[:date]
      lines.join("\n")
    end
end
