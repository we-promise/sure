# Fetches new messages from the order mailbox over IMAP and hands each to Action Mailbox. A
# fetched message is marked seen and moved to the processed folder (copied, where the server
# can't move or expunge a single message), so it is read once.
class PurchaseInbox::Poller
  MAX_MESSAGES = 50
  MAX_BYTES = 25.megabytes
  # net-imap waits for command responses without a deadline, so a server that keeps the
  # connection open but stops answering would hold the job (or the settings page) forever.
  SESSION_TIMEOUT = 5.minutes
  # The settings page's connection test runs in a web request and reads one status and one
  # message's headers, so it gives up much sooner than a poll.
  TEST_TIMEOUT = 30.seconds
  LOGOUT_TIMEOUT = 10.seconds
  DEFAULT_IMAP_FACTORY = ->(config) { Net::IMAP.new(config.host, port: config.port, ssl: config.ssl) }

  def self.test_connection(config: PurchaseInbox.config, imap_factory: DEFAULT_IMAP_FACTORY)
    new(config:, imap_factory:).test_connection
  end

  def initialize(config: PurchaseInbox.config, imap_factory: DEFAULT_IMAP_FACTORY)
    @config = config
    @imap_factory = imap_factory
  end

  # @return [Integer] messages stored as inbound emails
  def poll!
    session do |imap|
      imap.uid_search([ "UNSEEN" ]).first(MAX_MESSAGES).count { |uid| ingest(imap, uid) }
    end
  end

  # @return [Hash] ok:, message_count:, authserv_ids: (the host that wrote the topmost
  #   Authentication-Results on the latest message, to help fill the trusted host), error:
  def test_connection
    session(timeout: test_timeout) do |imap|
      count = imap.status(config.folder, [ "MESSAGES" ])["MESSAGES"]
      { ok: true, message_count: count, authserv_ids: latest_authserv_ids(imap), error: nil }
    end
  rescue Net::IMAP::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error, IOError => e
    { ok: false, message_count: nil, authserv_ids: [], error: PurchaseInbox.redact(e.message, config.password) }
  end

  private
    attr_reader :config, :imap_factory

    def session(timeout: session_timeout)
      imap = nil
      Timeout.timeout(timeout) do
        imap = imap_factory.call(config)
        imap.login(config.username, config.password)
        imap.select(config.folder)
        yield imap
      end
    ensure
      begin
        Timeout.timeout(logout_timeout) { imap&.logout }
      rescue Net::IMAP::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError, Timeout::Error
        nil # the connection is going away either way
      ensure
        imap&.disconnect
      end
    end

    def session_timeout = SESSION_TIMEOUT

    def test_timeout = TEST_TIMEOUT

    def logout_timeout = LOGOUT_TIMEOUT

    def ingest(imap, uid)
      size = imap.uid_fetch(uid, [ "RFC822.SIZE" ])&.first&.attr&.fetch("RFC822.SIZE", 0).to_i
      if size > MAX_BYTES
        imap.uid_store(uid, "+FLAGS", [ :Seen ])
        reject_too_large(imap, uid, size)
        move_to_processed(imap, uid)
        return false
      end

      # No answer for the body is retried on the next poll; an empty message is put away, so that
      # empty ones can't fill every poll's batch.
      raw = imap.uid_fetch(uid, "BODY.PEEK[]")&.first&.attr&.fetch("BODY[]", nil)
      return false if raw.nil?
      if raw.blank?
        imap.uid_store(uid, "+FLAGS", [ :Seen ])
        move_to_processed(imap, uid)
        return false
      end

      stored = store(raw)
      imap.uid_store(uid, "+FLAGS", [ :Seen ])
      move_to_processed(imap, uid)
      stored
    end

    # A message stored by an earlier poll isn't stored again: it is looked up first, as Action
    # Mailbox uploads the raw email before its insert finds the duplicate (and then returns nil).
    # Its routing is queued only after its commit, so a queue that was down then left it pending
    # with nothing to route it: queue it again. Should that raise, the message stays unseen for the
    # next poll. Routing the same email twice reuses its purchase.
    def store(raw)
      stored = ActionMailbox::InboundEmail.where(message_checksum: OpenSSL::Digest::SHA1.hexdigest(raw))
      return true if stored.none? && ActionMailbox::InboundEmail.create_and_extract_message_id!(raw)

      stored.select(&:pending?).each(&:route_later)
      false
    end

    # Listed with the mailbox's rejected emails, by its sender and subject from the envelope: the
    # message itself isn't fetched.
    def reject_too_large(imap, uid, size)
      envelope = imap.uid_fetch(uid, "ENVELOPE")&.first&.attr&.fetch("ENVELOPE", nil)
      sender = envelope&.from&.first
      DebugLogEntry.capture(
        category: "purchase_inbox",
        level: "info",
        message: "Order email rejected: too_large",
        source: "PurchasesMailbox",
        metadata: {
          reason: "too_large", size:,
          from: sender && [ sender.mailbox, sender.host ].compact.join("@"),
          subject: envelope&.subject && Mail::Encodings.value_decode(envelope.subject)
        }
      )
    end

    def move_to_processed(imap, uid)
      folder = config.processed_folder
      return if folder.blank?

      ensure_folder(imap, folder)
      capabilities = Array(imap.capability).map(&:upcase)
      if capabilities.include?("MOVE")
        imap.uid_move(uid, folder)
      else
        imap.uid_copy(uid, folder)
        # Only UID EXPUNGE removes just this message; a plain EXPUNGE would also remove what
        # other clients marked deleted. Without it the read (and seen) message stays put.
        if capabilities.include?("UIDPLUS")
          imap.uid_store(uid, "+FLAGS", [ :Deleted ])
          imap.uid_expunge(uid)
        end
      end
    rescue Net::IMAP::Error => e
      Rails.logger.warn("PurchaseInbox: could not move message #{uid}: #{e.message}")
    end

    def ensure_folder(imap, folder)
      return if @folder_ready

      imap.create(folder)
    rescue Net::IMAP::NoResponseError
      nil # already exists
    ensure
      @folder_ready = true
    end

    def latest_authserv_ids(imap)
      uid = imap.uid_search([ "ALL" ]).last
      return [] unless uid

      # Only that header, not the whole message with its attachments. Servers echo the section
      # name in their own letter case.
      attr = imap.uid_fetch(uid, "BODY.PEEK[HEADER.FIELDS (AUTHENTICATION-RESULTS)]")&.first&.attr
      raw = attr&.find { |name, _| name.to_s.upcase.start_with?("BODY[HEADER.FIELDS") }&.last
      return [] if raw.blank?

      # Only the topmost header is ever trusted, so only its server is worth configuring.
      field = Array(Mail.new(raw).header["Authentication-Results"]).first
      Array(field && PurchaseInbox::SenderResolver.authserv_id(field.value.to_s))
    end
end
