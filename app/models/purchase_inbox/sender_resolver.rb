# Decides whose an incoming email is, and whether it can be trusted. A manual forward comes from
# the user's own address (a `sender` route); an automatic forward keeps the shop's From and is
# delivered to the mailbox's plus address (a `tag` route) from an allowed shop domain. The tag is
# read only from the topmost Delivered-To, which the receiving server prepends; lower copies and
# To/Cc are written by the sender. A manual forward is always authenticated, an automatic one when
# sender authentication is on: the mail server's Authentication-Results must show DMARC pass for
# the From domain or DKIM pass aligned with it. Only the topmost Authentication-Results counts, and
# only if the configured mail server wrote it, since anyone can add such a header further down.
class PurchaseInbox::SenderResolver
  Result = Data.define(:user, :route_kind, :reason)

  # The leading token, or quoted string, of an Authentication-Results value.
  AUTHSERV_ID = /\A\s*(?:"((?:[^"\\]|\\.)*)"|([^\s;"]+))/

  # The mail server named at the start of an Authentication-Results value, downcased. RFC 8601
  # lets it be a quoted string: "\"mx.example\"; dkim=pass" names mx.example.
  def self.authserv_id(value)
    match = without_comments(value, keep_quoted: true).match(AUTHSERV_ID)
    match && (match[1]&.gsub(/\\(.)/, '\1') || match[2]).downcase
  end

  # A property ("header.d=") whose value may be a quoted string.
  PROPERTY_START = /[a-z][\w-]*\s*\.\s*[a-z][\w-]*\s*=\s*\z/i
  # A quoted property value kept: a single token, so it can't read as more properties or results.
  QUOTED_SINGLE_VALUE = /\A[^\s;"()\\]+\z/

  # The value without its RFC 8601 comments, and without its quoted strings unless keep_quoted:
  # the sender's own text can end up in either. "dkim=pass (header.d=a.example) header.d=b.example"
  # reads as "dkim=pass header.d=b.example". A property's quoted value that is a single token is
  # kept unquoted: header.d="a.example" reads as header.d=a.example.
  def self.without_comments(value, keep_quoted: false)
    kept = +""
    depth = 0
    quoted = escaped = false
    property = nil
    value.each_char do |char|
      in_quotes = quoted
      if escaped then escaped = false
      elsif char == "\\" && (quoted || depth.positive?) then escaped = true
      elsif quoted then quoted = char != '"'
      elsif char == "(" then depth += 1
      elsif depth.positive? then depth -= 1 if char == ")"
      elsif char == '"'
        quoted = true
        property = +"" if !keep_quoted && kept.match?(PROPERTY_START)
      else
        kept << char
        next
      end
      kept << (keep_quoted && (in_quotes || quoted) ? char : " ")
      next unless property && in_quotes

      if quoted
        property << char
      else
        kept << property if property.match?(QUOTED_SINGLE_VALUE)
        property = nil
      end
    end
    kept.squeeze(" ")
  end

  def initialize(mail, config: PurchaseInbox.config)
    @mail = mail
    @config = config
  end

  def result
    route = tag_route || sender_route
    return failure("unknown_sender") unless route
    return failure("sender_not_authenticated") if requires_auth?(route) && !authenticated?

    Result.new(user: route.user, route_kind: route.kind, reason: nil)
  end

  def from_address
    @from_address ||= Array(mail.from).first.to_s.strip.downcase
  end

  private
    attr_reader :mail, :config

    def failure(reason)
      Result.new(user: nil, route_kind: nil, reason:)
    end

    def from_domain
      from_address.split("@", 2).last.to_s
    end

    def tag_route
      return unless shop_domain?(from_domain)

      tag = tag_of(delivered_to)
      PurchaseInboxRoute.tag.includes(:user).find_by(value: tag) if tag
    end

    # The plus tag of an address on the mailbox itself, e.g. "bob" in orders+bob@example.com. The
    # mailbox's own name may hold a "+" too (orders+team@): the tag is whatever follows all of it.
    def tag_of(address)
      return if address.blank?

      local, domain = address.split("@", 2)
      mailbox_local, mailbox_domain = config.username.to_s.downcase.split("@", 2)
      return if mailbox_domain.blank? || domain != mailbox_domain

      prefix = "#{mailbox_local}+"
      local.delete_prefix(prefix).presence if local.to_s.start_with?(prefix)
    end

    def sender_route
      PurchaseInboxRoute.sender.includes(:user).find_by(value: from_address) if from_address.present?
    end

    def delivered_to
      field = Array(mail.header["Delivered-To"]).first
      field&.value.to_s[/[^\s<>,;"]+@[^\s<>,;"]+/]&.downcase
    end

    def shop_domain?(domain)
      domain.present? && config.shop_domains.any? { |shop| domain == shop || domain.end_with?(".#{shop}") }
    end

    # A sender route trusts From alone, which anyone can write, so it is always verified. Turning
    # verification off only lets an allowed shop's mail through at a plus address.
    def requires_auth?(route)
      route.sender? || config.require_sender_auth
    end

    def authenticated?
      return false unless Array(mail.from).one?

      results = trusted_results
      return false unless results

      # RFC 8601 allows spaces around "=": "dkim = pass header.d = shop.example".
      methods = results.gsub(/\s*=\s*/, "=").split(";").map(&:strip)
      methods.any? { |method| dmarc_pass?(method) || dkim_pass?(method) }
    end

    # The topmost Authentication-Results, the one the receiving server added last, and only if the
    # configured server wrote it. A lower header with the server's name may be the sender's own when
    # the server didn't check the message. Mail keeps repeated headers in their order in the message.
    def trusted_results
      return if config.authserv_id.blank?

      value = Array(mail.header["Authentication-Results"]).first&.value
      self.class.without_comments(value.to_s) if value && self.class.authserv_id(value.to_s) == config.authserv_id
    end

    def dmarc_pass?(method)
      return false unless method.match?(/\Admarc=pass\b/)

      method[/header\.from=([^\s;]+)/, 1]&.downcase == from_domain
    end

    def dkim_pass?(method)
      return false unless method.match?(/\Adkim=pass\b/)

      domain = method[/header\.d=([^\s;]+)/, 1] || method[/header\.i=[^@\s;]*@([^\s;]+)/, 1]
      domain.present? && aligned?(domain)
    end

    # The authenticated domain is the From domain or a parent of it.
    def aligned?(domain)
      domain = domain.downcase
      from_domain == domain || from_domain.end_with?(".#{domain}")
    end
end
