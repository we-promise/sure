require "open3"
require "timeout"

# Reads MoneyMoney's SQLCipher-encrypted database read-only.
#
# The passphrase is handed to the child process on stdin and nowhere else: not
# in argv (which `ps` shows to every user on the machine), not in a temp file,
# not in an environment variable, and not on this object's inspection.
class MoneyMoneyImport::Source
  class Error < StandardError; end
  class WrongPassword < Error; end
  class StatementRejected < Error; end

  BINARY = "sqlcipher"
  TIMEOUT_SECONDS = 120

  # Only statements that cannot write. The connection is opened read-only too,
  # so this is the second of two guards rather than the only one.
  READ_ONLY_STATEMENT = /\A\s*(?:SELECT|WITH)\b/i

  def initialize(path:, password:)
    @path = path
    @password = password.to_s
  end

  # Returns the first result set as an array of hashes keyed by column name.
  def rows(sql)
    raise StatementRejected, "source only accepts SELECT statements" unless sql.match?(READ_ONLY_STATEMENT)

    stdout, stderr, status = execute(script(sql))
    raise failure(sql, stderr) unless status.success?

    parse_csv(stdout)
  end

  def inspect
    "#<#{self.class.name} path=#{@path.inspect}>"
  end

  private
    # A single session running one query, so the key is set exactly once and
    # never repeated into a second statement.
    # sqlcipher's shell prints a bare "ok" on stdout for a successful
    # `PRAGMA key` (and for other pragmas), which would land in front of the CSV
    # header. Its output is sent to /dev/null for the pragma and restored for the
    # query, so the CSV stream starts at the header line.
    def script(sql)
      <<~SQL
        .output /dev/null
        PRAGMA key=#{quoted_key};
        .output stdout
        .mode csv
        .headers on
        #{sql.strip};
      SQL
    end

    # PRAGMA takes no bind parameters, so the value has to be a literal. A
    # single quote is the only character that can end it.
    def quoted_key
      "'#{@password.gsub("'", "''")}'"
    end

    def execute(input)
      Timeout.timeout(TIMEOUT_SECONDS) do
        Open3.capture3(BINARY, "-readonly", @path, stdin_data: input)
      end
    rescue Errno::ENOENT
      raise Error, "#{BINARY} is not installed in this environment"
    rescue Timeout::Error
      raise Error, "reading the database timed out after #{TIMEOUT_SECONDS}s"
    end

    # A wrong passphrase and a statement the database refuses both end as a
    # nonzero exit, so the message decides which one this was. Only the first is
    # worth asking the person to retype.
    def failure(sql, stderr)
      message = failure_message(stderr)
      return WrongPassword.new(message) if passphrase_failure?(message)

      DebugLogEntry.capture(
        category: "import",
        level: "error",
        message: "MoneyMoney database query failed: #{message}",
        source: self.class.name,
        metadata: { statement: sql.to_s.strip[0, 200], error: message }
      )
      StatementRejected.new(message)
    end

    # What sqlcipher says when the key did not open the database, or when it did
    # not say anything useful.
    def passphrase_failure?(message)
      message.empty? || message.match?(/encrypted|not a database|unable to open database/i)
    end

    # sqlcipher's own message; it never echoes the key.
    def failure_message(stderr)
      message = stderr.to_s.gsub(/\s+/, " ").strip
      # .empty?, not .blank?: this class must not depend on ActiveSupport.
      if message.empty?
        return "the database could not be opened (wrong passphrase or not a MoneyMoney database)"
      end

      message
    end

    def parse_csv(stdout)
      require "csv"
      CSV.parse(csv_body(stdout), headers: true, liberal_parsing: true).map(&:to_h)
    rescue CSV::MalformedCSVError => error
      raise Error, "the database answered with something that is not CSV: #{error.message}"
    end

    # Defence in depth for the "ok" line above: if a sqlcipher build writes it
    # before honouring `.output`, the header is still the first line that is not
    # a bare "ok".
    def csv_body(stdout)
      text = stdout.to_s
      text = text.sub(/\Aok\r?\n/, "") while text.start_with?("ok\n", "ok\r\n")
      text
    end
end
