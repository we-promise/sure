class Import < ApplicationRecord
  MaxRowCountExceededError = Class.new(StandardError)
  AlreadyPublishedError = Class.new(StandardError)
  NotPublishableError = Class.new(StandardError)
  # A wizard edit or a publish holds the import (#with_publish_lock).
  PublishBusyError = Class.new(StandardError)
  PUBLISH_LOCK_NAMESPACE = 4015
  # reason is :accounts or :rules (see #publish_refusal_for).
  class PublishNotAllowedError < StandardError
    MESSAGE_KEYS = {
      accounts: "accounts.not_authorized",
      rules: "imports.publish.rules_admin_only",
      guest_categories_or_tags: "imports.publish.guest_new_categories_or_tags"
    }.freeze
    # The API answers in English whatever the request's locale.
    API_MESSAGES = {
      accounts: "You don't have write access to every account this import writes to",
      rules: "This import includes rules, which only an admin can import",
      guest_categories_or_tags: "Guests cannot create categories or tags"
    }.freeze

    attr_reader :reason

    def initialize(reason)
      @reason = reason
      super(I18n.t(MESSAGE_KEYS.fetch(reason)))
    end

    def api_message
      API_MESSAGES.fetch(reason)
    end
  end
  MappingError = Class.new(StandardError)
  # A second publish (or a reread) already owns the record: the caller should
  # refresh rather than queue another job. Subclasses RuntimeError so existing
  # callers that treat an unpublishable import as a runtime failure still do.
  AlreadyClaimedError = Class.new(RuntimeError)
  EnqueueFailedError = Class.new(StandardError)
  # ArgumentError so a blank date found while reconciling a row still takes the
  # existing "offer it for review" rescue instead of being dropped.
  InvalidRowDataError = Class.new(ArgumentError)

  # A hard-killed worker (OOM, SIGKILL during deploy) loses its in-flight job
  # permanently, wedging the record in importing/reverting with no UI recourse.
  # After this idle window the job is presumed lost and the user may force the
  # record into a retryable terminal status. Imports finish in minutes, so an
  # hour of silence dwarfs any legitimate run.
  PRESUMED_LOST_AFTER = 1.hour

  # The automated counterpart to the manual escape hatch above: SyncCleanerJob
  # reaps records stuck past this longer window (see Import.clean).
  STUCK_AFTER = 6.hours

  # User-facing (shown as the import's error in the UI), so resolved through
  # i18n at call time rather than frozen at boot.
  def self.lost_error_message
    I18n.t(
      "imports.errors.presumed_lost",
      default: "Marked as failed after the background job was presumed lost. The imported data was rolled back — you can safely try again."
    )
  end

  # User-facing (shown as the import's error in the UI). Resolved at reap
  # time; the sweep runs from cron so this snapshots the default locale.
  def self.interrupted_error_message
    I18n.t(
      "imports.errors.interrupted",
      default: "The background worker was interrupted before this finished. Imported data was rolled back — you can safely try again."
    )
  end

  # User-facing (shown as the import's error and as the publish request's alert).
  def self.blank_date_error_message
    I18n.t("imports.errors.blank_dates", default: "Enter a date for every row before publishing.")
  end

  # Shared CSV upload/content limit for web and API imports, including preflight.
  MAX_CSV_SIZE = 10.megabytes
  MAX_PDF_SIZE = 25.megabytes
  ALLOWED_CSV_MIME_TYPES = %w[text/csv text/plain application/vnd.ms-excel application/csv].freeze
  ALLOWED_PDF_MIME_TYPES = %w[application/pdf].freeze

  DOCUMENT_TYPES = %w[bank_statement credit_card_statement investment_statement financial_document contract other].freeze

  TYPES = %w[TransactionImport TradeImport AccountImport MintImport ActualImport YnabImport MonarchImport CategoryImport RuleImport MerchantImport PdfImport QifImport SureImport].freeze
  # Imports that write family-wide configuration (categories, tags, rules,
  # merchants), which guests may view but not change.
  FAMILY_CONFIG_TYPES = %w[CategoryImport MerchantImport RuleImport SureImport MonarchImport].freeze
  SIGNAGE_CONVENTIONS = %w[inflows_positive inflows_negative]
  SEPARATORS = [ [ "Comma (,)", "," ], [ "Semicolon (;)", ";" ] ].freeze

  def self.separator_options
    [
      [ I18n.t("activerecord.attributes.import.col_seps.comma"), "," ],
      [ I18n.t("activerecord.attributes.import.col_seps.semicolon"), ";" ]
    ]
  end

  NUMBER_FORMATS = {
    "1,234.56" => { separator: ".", delimiter: "," },  # US/UK/Asia
    "1.234,56" => { separator: ",", delimiter: "." },  # Most of Europe
    "1 234,56" => { separator: ",", delimiter: " " },  # French/Scandinavian
    "1,234"    => { separator: "",  delimiter: "," }   # Zero-decimal currencies like JPY
  }.freeze

  # 2-digit years are ambiguous (Ruby's %y assumes 1969-2068), so this is kept
  # out of Family::DATE_FORMATS (the global preference) and only offered when
  # mapping a CSV file, where the user can see and verify a preview against
  # their own data (maintainer decision on PR #531).
  CSV_ONLY_DATE_FORMATS = [
    [ "DD/MM/YY", "%d/%m/%y" ]
  ].freeze

  def self.reasonable_date_range
    Date.new(1970, 1, 1)..Date.today.next_year(5)
  end

  def self.max_csv_size
    MAX_CSV_SIZE
  end

  AMOUNT_TYPE_STRATEGIES = %w[signed_amount custom_column].freeze

  belongs_to :family
  belongs_to :account, optional: true
  belongs_to :account_statement, optional: true
  belongs_to :import_session, optional: true
  belongs_to :published_by, class_name: "User", optional: true
  # A tool's derived import keeps its source so a retry returns the same draft.
  belongs_to :source_import, class_name: "Import", optional: true

  before_validation :set_default_number_format
  before_validation :ensure_utf8_encoding
  before_save :ensure_utf8_encoding
  before_save :strip_null_bytes_from_raw_file_str
  # A claim's kind lasts only as long as the claim: every write that leaves `importing` ends it.
  before_save { self.claim = nil unless importing? }
  normalizes :client_chunk_id, with: ->(value) { value.strip.presence }

  scope :ordered, -> { order(created_at: :desc) }
  scope :ordered_by_sequence, -> { order(:sequence, :created_at) }
  # The imports +user+ may view. A statement-backed import is as private as its
  # statement; any other import is visible to the whole family.
  scope :viewable_by, ->(user) {
    family_imports = where(family_id: user.family_id)
    family_imports.where(account_statement_id: nil)
      .or(family_imports.where(account_statement_id: AccountStatement.viewable_by(user).select(:id)))
  }

  enum :status, {
    pending: "pending",
    complete: "complete",
    importing: "importing",
    cancelled: "cancelled",
    reverting: "reverting",
    revert_failed: "revert_failed",
    failed: "failed"
  }, validate: true, default: "pending"

  validates :type, inclusion: { in: TYPES }
  validates :amount_type_strategy, inclusion: { in: AMOUNT_TYPE_STRATEGIES }
  validates :col_sep, inclusion: { in: SEPARATORS.map(&:last) }
  validates :signage_convention, inclusion: { in: SIGNAGE_CONVENTIONS }, allow_nil: true
  validates :number_format, presence: true, inclusion: { in: NUMBER_FORMATS.keys }
  validates :sequence, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validates :client_chunk_id, length: { maximum: 255 }, allow_blank: true
  validates :checksum, length: { is: 64 }, allow_blank: true
  validate :custom_column_import_requires_identifier
  validates :rows_to_skip, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :account_belongs_to_family
  validate :import_session_belongs_to_family
  validate :session_chunk_metadata
  validate :session_payloads_are_json_objects
  validate :rows_to_skip_within_file_bounds

  has_many :rows, dependent: :destroy
  # Who published the import, or asked to undo it, for the job that does so. Not saved.
  attr_accessor :publisher_id
  # What match_accounts_by_name found when the import was published, for the job.
  # Encrypted, because it has account names in it and a failed job's arguments
  # are logged. Not saved.
  attr_accessor :encrypted_account_matches

  has_many :mappings, dependent: :destroy
  has_many :accounts, dependent: :destroy
  has_many :entries, dependent: :destroy

  class << self
    # Whether POST /api/v1/imports can create this type. A subclass whose
    # setup only the web flow collects overrides it to false.
    def api_creatable?
      true
    end

    def api_creatable_types
      TYPES.select { |type| type.constantize.api_creatable? }
    end

    # Reaps imports whose job died mid-flight. import! runs in a single DB
    # transaction, so which side of its commit the worker died on is
    # observable: no rows attached → the data rolled back, failing the record
    # re-enables the "Try again" path; rows attached → the job died between
    # the commit and the status write, so the truthful terminal state is
    # complete (re-enabling retry there would double-import types without row
    # dedup, e.g. TradeImport). Reverts that died the same way go to
    # revert_failed so the revert can be retried. PdfImports are excluded
    # (their statuses double as processing claims, see PdfImport.clean), and
    # so are session-owned chunks — ImportSession.clean reconciles those
    # within the session flow.
    def clean
      where(status: [ :importing, :reverting ])
        .where.not(type: "PdfImport")
        .where(import_session_id: nil)
        .where("updated_at < ?", STUCK_AFTER.ago)
        .includes(:family)
        .find_each do |import|
          reap_stuck!(import)
        rescue => e
          # One bad record must not abort the sweep for every other stuck
          # import this hour.
          Rails.logger.error("Import.clean failed for #{import.type} #{import.id}: #{e.class}: #{e.message}")
          Sentry.capture_exception(e) { |scope| scope.set_tags(record_type: import.type, record_id: import.id) } if defined?(Sentry)
        end
    end

    def reap_stuck!(import)
      needs_sync = false
      # Read before the lock: with_lock reloads the row and drops the
      # association cache, which would turn the sweep's preload into an N+1.
      family = import.family

      # Same guard Sync#perform gained in #2680: between the sweep query
      # and this row the owning job may have finished (or another sweep
      # won), so re-check staleness under a row lock before mutating.
      import.with_lock do
        next unless import.reapable_since?(STUCK_AFTER.ago)

        previous_status = import.status
        if previous_status == "reverting"
          import.update!(status: :revert_failed, error: interrupted_error_message)
        elsif import.data_committed?
          import.update!(status: :complete, error: nil)
          needs_sync = true
        else
          import.update!(status: :failed, error: interrupted_error_message)
        end

        DebugLogEntry.capture(
          category: "background_jobs",
          level: "warn",
          message: "Reaped #{import.type} stuck in #{previous_status} for over #{STUCK_AFTER.inspect} (→ #{import.status})",
          source: name,
          family: family,
          metadata: { record_type: import.type, record_id: import.id, previous_status: previous_status, new_status: import.status }
        )
      end

      # Outside the row-lock transaction: Rails doesn't defer enqueues to
      # after-commit by default, so enqueuing inside the lock could hand
      # Sidekiq a job before the status write is visible.
      family.sync_later if needs_sync
    end

    def parse_csv_str(csv_str, col_sep: ",")
      CSV.parse(
        normalize_line_endings(csv_str).strip,
        headers: true,
        col_sep: col_sep,
        converters: [ ->(str) { str&.strip } ],
        liberal_parsing: true
      )
    end

    # Ruby's CSV auto-detects the row separator from the first newline it sees
    # (ignoring quotes), so files mixing LF and CRLF (e.g. a quoted multi-line
    # header followed by CRLF rows) fail to parse. Normalize to LF first.
    def normalize_line_endings(csv_str)
      (csv_str || "").gsub(/\r\n?/, "\n")
    end

    # Attempts to identify the best-matching date format from a list of candidates
    # by trying to parse sample date strings with each format.
    #
    # Returns the strptime format string (e.g. "%m-%d-%Y") that best matches the
    # samples, or the +fallback+ when no candidate can parse any sample.
    #
    # Scoring:
    #   1. Formats that parse ALL samples beat those that only parse some.
    #   2. Among equal parse counts, formats whose parsed dates fall within a
    #      reasonable range (1970..today+5y) score higher.
    #
    # Reads the first +limit+ distinct samples; a nil +limit+ reads them all.
    def detect_date_format(samples, candidates: Family::DATE_FORMATS.map(&:last), fallback: "%Y-%m-%d", limit: 50)
      return fallback if samples.blank?

      cleaned = samples.map(&:to_s).reject(&:blank?).uniq
      cleaned = cleaned.first(limit) if limit
      return fallback if cleaned.empty?

      reasonable_range = reasonable_date_range

      scored = candidates.map do |fmt|
        parsed_count     = 0
        reasonable_count = 0

        cleaned.each do |s|
          begin
            date = Date.strptime(s, fmt)
          rescue Date::Error, ArgumentError
            next
          end
          next unless date

          parsed_count += 1
          reasonable_count += 1 if reasonable_range.cover?(date)
        end

        { format: fmt, parsed: parsed_count, reasonable: reasonable_count }
      end

      # Filter to candidates that parsed at least one sample
      viable = scored.select { |s| s[:parsed] > 0 }
      return fallback if viable.empty?

      best = viable.max_by { |s| [ s[:parsed], s[:reasonable] ] }
      best[:format]
    end
  end

  # user: who publishes; checked and recorded with the status change. nil
  # only for a publish no user asked for.
  # The claim token is also stored in reread_token: a delayed reread job must
  # not match it, and a failing enqueue must not release a newer attempt's claim.
  def publish_later(user:)
    token = SecureRandom.uuid
    previous, account_matches = claim_for_publish!(user, token)

    enqueued = begin
      account_matches &&= account_match_encryptor.encrypt_and_sign(account_matches)
      ImportJob.perform_later(self, publish_token: token, publisher_id: user&.id, account_matches:)
    rescue StandardError => e
      release_publish_claim!(previous, token)
      raise EnqueueFailedError, e.message
    end

    return enqueued if enqueued

    release_publish_claim!(previous, token)
    raise EnqueueFailedError, "Import job could not be enqueued"
  end

  # Re-checks the import and its publisher, and marks it importing, under
  # the publish lock wizard edits hold and the row lock a statement's
  # account change (PdfImport#assign_account!) and a reread take, so a
  # second publish finds it claimed and no edit writes after the claim.
  # Returns the status and publisher it replaced, as read under the lock, and
  # what #match_accounts_by_name found for the job.
  def claim_for_publish!(user, token)
    with_publish_lock do
      prepare_publish_claim!
      claim_under_row_lock!(user, token)
    end
  end

  # Serialises a wizard edit (ImportGuestGuardable) with a publish, so an
  # edit that checked the status can't write after the import is claimed.
  # A session-level advisory lock rather than a row lock: a transaction
  # around the edit would join the edit's own and could commit half of a
  # failed one. It gives up after a few seconds with PublishBusyError.
  def with_publish_lock
    connection = self.class.lease_connection
    key = [ PUBLISH_LOCK_NAMESPACE, id.to_s ]
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + self.class.publish_lock_wait
    until connection.select_value(self.class.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?, hashtext(?))", *key ]))
      raise PublishBusyError, "Import #{id} is being changed or published" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.05
    end

    begin
      yield
    ensure
      release_publish_lock(connection, key)
    end
  end

  def self.publish_lock_wait
    5
  end

  def claim_under_row_lock!(user, token)
    with_lock do
      # complete means a competing request finished publishing between the
      # controller's check and this claim; importing means another job owns it.
      raise AlreadyClaimedError, "Import is already claimed" if importing? || reverting? || complete?
      raise AlreadyPublishedError, "Import #{id} is #{status}" unless changeable?
      raise MaxRowCountExceededError if row_count_exceeded?
      raise InvalidRowDataError, self.class.blank_date_error_message if blank_dates?
      raise NotPublishableError, "Import was uploaded but has rows to fix before it can be published." unless publishable?

      refusal = user && publish_refusal_for(user)
      raise PublishNotAllowedError.new(refusal) if refusal

      account_matches = match_accounts_by_name(user)
      previous = { status: status, published_by_id: published_by_id }
      update!(status: :importing, published_by: user, reread_token: token, claim: "publish")
      [ previous, account_matches ]
    end
  end

  # An unlock that can't run (an aborted transaction, a broken connection)
  # would leave the lock with the pooled connection; discarding the
  # connection ends its session, which releases it.
  def release_publish_lock(connection, key)
    connection.execute(self.class.sanitize_sql_array([ "SELECT pg_advisory_unlock(?, hashtext(?))", *key ]))
  rescue StandardError
    connection.throw_away!
    raise
  end
  private :claim_under_row_lock!, :release_publish_lock

  # Brings what the claim's checks read up to date with the import as it is
  # under the publish lock, so no wizard edit lands between the two.
  def prepare_publish_claim!
  end
  private :prepare_publish_claim!

  # Whether the web wizard may still change the import: one published is
  # being, or has been, written into the family, and an import session's
  # chunk changes only through its session (ImportSession#attach_chunk!).
  def changeable?
    (pending? || failed?) && import_session_id.nil?
  end

  # The IDs of the accounts the file's account names match, by name, for an
  # import that matches them without saved mappings. The job is given them, so a
  # share or name that changes while it waits can't send rows somewhere else.
  # Subclasses that do this override it.
  def match_accounts_by_name(user)
    nil
  end

  # The same IDs in the job, by account name. Empty outside it.
  def matched_account_ids
    @matched_account_ids ||= encrypted_account_matches ? account_match_encryptor.decrypt_and_verify(encrypted_account_matches) : {}
  end

  # Whether publishing would change existing records even when the dry run
  # counts nothing new. Subclasses that do this override it.
  def changes_existing_records?
    false
  end

  # Whether import! already committed rows for this import. Distinguishes a
  # job that died mid-import (single transaction → rolled back, nothing
  # attached) from one that died after the data landed but before the status
  # write. Covers entry-producing imports and account-producing ones
  # (AccountImport creates accounts, not entries).
  def data_committed?
    entries.exists? || accounts.exists?
  end

  # Reaper guard: still wedged in a job-owned status and untouched since the
  # sweep's cutoff. Called under the record's row lock (fresh read).
  def reapable_since?(cutoff)
    %w[importing reverting].include?(status) && updated_at < cutoff
  end

  def publish(publish_token: nil)
    # A redelivered or stray ImportJob must not re-import data that already
    # committed (types without row dedup would double-apply), and must not
    # race a revert that owns the record. A failed import is deliberately NOT
    # blocked: its transaction rolled back, so a re-run is a safe retry.
    if complete? || reverting? || revert_failed?
      DebugLogEntry.capture(
        category: "background_jobs",
        level: "warn",
        message: "Import publish skipped: job redelivered while record was #{status}",
        source: self.class.name,
        family: family,
        metadata: { record_type: type, record_id: id, status: status }
      )
      return
    end

    # Consume the claim under the row lock before doing any work. A duplicate
    # delivery can then no longer pass the check while another one is importing,
    # and a reread that took over in the meantime keeps its own claim untouched.
    claimed = false
    if publish_token.present?
      with_lock do
        unless importing? && reread_token == publish_token
          DebugLogEntry.capture(
            category: "background_jobs",
            level: "warn",
            message: "Import publish skipped: stale publish claim",
            source: self.class.name,
            family: family,
            metadata: { record_type: type, record_id: id, status: status }
          )
          return
        end

        update!(reread_token: nil)
        claimed = true
      end
    end

    raise MaxRowCountExceededError if row_count_exceeded?
    raise InvalidRowDataError, self.class.blank_date_error_message if blank_dates?

    transaction do
      require_publisher_access!
      import!
    end

    family.sync_later
    EntryScheduledSyncJob.schedule_for_entries(entries)

    if publish_token.present?
      with_lock { update!(status: :complete, reread_token: nil) if importing? }
    else
      update!(status: :complete, reread_token: nil)
    end
  rescue => error
    raise if publish_token.present? && !claimed   # the claim was never checked: let the job retry

    if publish_token.present? && claimed
      with_lock { update!(status: :failed, error: error.message, reread_token: nil) if importing? }
    elsif publish_token.blank? && !complete?   # a PdfImport completes with its ledger transaction
      update!(status: :failed, error: error.message, reread_token: nil)
    end
  end

  def revert_later(user: Current.user)
    raise "Import is not revertable" unless revertable?

    update! status: :reverting

    RevertImportJob.perform_later(self, publisher_id: user&.id)
  end

  def presumed_lost?
    (importing? || reverting?) && updated_at < PRESUMED_LOST_AFTER.ago
  end

  # Escape hatch for imports whose background job died mid-flight. Only
  # allowed once the record has been idle past PRESUMED_LOST_AFTER, and the
  # with_lock re-check means a job finishing between page render and button
  # click wins. Every import! runs in a single DB transaction, so a lost job
  # rolled its data back — failing the record is safe and re-enables the
  # existing "Try again" (failed) / revert-retry (revert_failed) paths.
  def force_fail!(error_message = self.class.lost_error_message)
    with_lock do
      return false unless presumed_lost?

      update!(
        status: reverting? ? :revert_failed : :failed,
        error: error_message,
        reread_token: nil
      )
    end

    true
  end

  def revert
    Import.transaction do
      require_publisher_access!
      accounts.destroy_all
      # Split parts carry the import too (Entry#split! copies it), but may
      # only be destroyed through their parent, which takes them along.
      entries.where(parent_entry_id: nil).destroy_all
      revert_derived_state!
    end

    family.sync_later

    update! status: status_after_revert
  rescue => error
    update! status: :revert_failed, error: error.message
  end

  def csv_rows
    @csv_rows ||= parsed_csv
  end

  def csv_headers
    parsed_csv.headers
  end

  def csv_sample
    @csv_sample ||= parsed_csv.first(2)
  end

  def dry_run
    mappings = {
      transactions: rows_count,
      categories: Import::CategoryMapping.for_import(self).creational.count,
      tags: Import::TagMapping.for_import(self).creational.count
    }

    mappings.merge(
      accounts: Import::AccountMapping.for_import(self).creational.count,
    ) if account.nil?

    mappings
  end

  def required_column_keys
    []
  end

  # Returns false for import types that don't need CSV column mapping (e.g., PdfImport).
  # Override in subclasses that handle data extraction differently.
  def requires_csv_workflow?
    true
  end

  # Subclasses that require CSV workflow must override this.
  # Non-CSV imports (e.g., PdfImport) can return [].
  def column_keys
    raise NotImplementedError, "Subclass must implement column_keys"
  end

  def generate_rows_from_csv
    rows.destroy_all

    mapped_rows = csv_rows.map.with_index(1) do |row, index|
      {
        source_row_number: index,
        account: csv_value(row, account_col_label, "account", "account_name").to_s,
        date: csv_value(row, date_col_label, "date").to_s,
        qty: sanitize_number(csv_value(row, qty_col_label, "qty", "quantity")).to_s,
        ticker: csv_value(row, ticker_col_label, "ticker").to_s,
        exchange_operating_mic: csv_value(row, exchange_operating_mic_col_label, "exchange_operating_mic").to_s,
        price: sanitize_number(csv_value(row, price_col_label, "price")).to_s,
        amount: sanitize_number(csv_value(row, amount_col_label, *csv_fallback_headers(:amount, "amount", "balance")), parentheses_negative: amount_type_strategy != "custom_column").to_s,
        currency: (csv_value(row, currency_col_label, "currency") || default_currency).to_s,
        name: (csv_value(row, name_col_label, "name") || default_row_name).to_s,
        category: csv_value(row, category_col_label, "category").to_s,
        tags: csv_value(row, tags_col_label, "tags").to_s,
        entity_type: csv_value(row, entity_type_col_label, *csv_fallback_headers(:entity_type, "entity_type", "account_type", "type")).to_s,
        notes: csv_value(row, notes_col_label, "notes").to_s
      }
    end

    rows.insert_all!(mapped_rows)
    update_column(:rows_count, rows.count)
  end

  # user: whose view of the family's accounts the account names are matched in.
  def sync_mappings(user: Current.user)
    transaction do
      mapping_steps.each do |mapping_class|
        mappables_by_key = mapping_class.mappables_by_key(self, user: user)

        updated_mappings = mappables_by_key.map do |key, mappable|
          mapping = mappings.find_or_initialize_by(key: key, import: self, type: mapping_class.name)
          mapping.mappable = mappable
          mapping.create_when_empty = key.present? && mappable.nil?
          mapping
        end

        updated_mappings.each { |m| m.save(validate: false) }
        mappings.where(type: mapping_class.name).where.not(id: updated_mappings.map(&:id)).destroy_all
      end
    end
  end

  # Owns the accounts an import creates from the names in a file, so that the
  # publisher's next import matches them. nil, for a job queued without a
  # publisher, leaves the default owner; a publisher who left stops the import.
  def publisher
    return unless publisher_id

    family.users.find_by(id: publisher_id, active: true) ||
      raise(MappingError, "The person who published this import is no longer in the family.")
  end

  # The request checked this too, but access can be taken away while the job
  # waits. Jobs queued without a publisher were only checked by the request.
  def require_publisher_access!
    return unless publisher_id

    user = publisher
    if user.guest? && (family_config? || creates_categories_or_tags?)
      raise MappingError, "Guests can't add categories or tags, or change other family settings, with an import."
    end
    raise MappingError, "You no longer have write access to every account in this import." unless accounts_writable_by?(user)
  end

  # The accounts a name in the file may be matched to: a match, or a refusal
  # because of one, would tell the user that an account they can't see exists.
  # All of the family's when no user is given.
  def matchable_accounts(user)
    user ? family.accounts.accessible_by(user) : family.accounts
  end

  # Narrows sync_mappings' account matches for an import that can publish
  # without a review step. A name is kept only when it matches exactly one
  # account the user can see. A duplicate, hidden, or unknown name is left
  # unassigned, so all three look the same and none creates an account.
  def match_accounts_visible_to(user)
    account_mappings = mappings.accounts.to_a
    visible = family.accounts.accessible_by(user).where(name: account_mappings.map(&:key)).group_by(&:name)

    account_mappings.each do |mapping|
      matches = visible.fetch(mapping.key, [])
      mapping.mappable = matches.one? ? matches.first : nil
      mapping.create_when_empty = false
      mapping.save(validate: false)
    end
    mappings.reset
  end

  def mapping_steps
    []
  end

  def rows_ordered
    rows.ordered
  end

  def uploaded?
    raw_file_str.present?
  end

  def configured?
    uploaded? && rows_count > 0
  end

  def configured_for_status_detail?
    configured?
  end

  def cleaned?
    configured? && rows.all?(&:valid?)
  end

  def publishable?
    cleaned? && mappings.all?(&:valid?)
  end

  def cleaned_from_validation_stats?(invalid_rows_count:)
    configured? && invalid_rows_count.zero?
  end

  def publishable_from_validation_stats?(invalid_rows_count:)
    cleaned_from_validation_stats?(invalid_rows_count: invalid_rows_count) && mappings.all?(&:valid?)
  end

  def mapping_status_counts
    mappable_ids = mappings.pluck(:mappable_id)

    {
      mappings_count: mappable_ids.size,
      unassigned_mappings_count: mappable_ids.count(&:nil?)
    }
  end

  def revertable?
    complete? || revert_failed?
  end

  # Whether the wizard's upload and configuration steps are closed even to
  # someone who may edit the import. Subclasses that need this override it.
  def configuration_locked?
    false
  end

  def family_config?
    FAMILY_CONFIG_TYPES.include?(type)
  end

  # The viewable_by scope's rule for a single import.
  def viewable_by?(user)
    user.present? && self.class.viewable_by(user).exists?(id)
  end

  # Guests may view family configuration but not change it, so they may only
  # edit an import that doesn't write family configuration and isn't being
  # (or already) published.
  def editable_by?(user)
    return true unless user&.guest?

    changeable? && !family_config?
  end

  # Whether publishing would add new categories or tags to the family.
  def creates_categories_or_tags?
    mappings.creational.where(type: %w[Import::CategoryMapping Import::TagMapping]).where.not(key: [ nil, "" ]).exists?
  end

  # Whether the user may write to every account this import targets (its own
  # account, account mappings), has already written into (entries), or created.
  # The ones it created may be private to whoever published it.
  def accounts_writable_by?(user)
    ids = [ account_id ]
    ids += mappings.accounts.where.not(mappable_id: nil).pluck(:mappable_id)
    ids += entries.distinct.pluck(:account_id)
    ids += preexisting_target_account_ids
    ids += accounts.pluck(:id)
    ids = ids.compact.uniq
    return true if ids.empty?
    return false if user.nil?

    (ids - family.accounts.writable_by(user).where(id: ids).pluck(:id)).empty?
  end

  # Why the user may not publish this import, or nil: :accounts when it
  # writes into an account they can't write, :rules when it writes rules and
  # they are not an admin, :guest_categories_or_tags when a guest's import
  # would add categories or tags. Imports are family records any member can
  # reach, so importing rules stays an admin's job (Family::DataImporter
  # decides who the imported rules act for).
  def publish_refusal_for(user)
    return :accounts unless accounts_writable_by?(user)
    return :rules if !user&.admin? && writes_rules?

    :guest_categories_or_tags if user&.guest? && creates_categories_or_tags?
  end

  def writes_rules?
    false
  end

  # Existing family accounts the import resolves on its own at publish time
  # (e.g. by name). Subclasses that do this override it.
  def preexisting_target_account_ids
    []
  end

  def has_unassigned_account?
    mappings.accounts.where(key: "").any?
  end

  def requires_account?
    family.accounts.empty? && has_unassigned_account?
  end

  # Hook for subclasses that recognise a known file format on upload
  def preset_for_uploaded_csv
  end

  # Used to optionally pre-fill the configuration for the current import
  def suggested_template
    family.imports
          .complete
          .where(account: account, type: type)
          .order(created_at: :desc)
          .first
  end

  def apply_template!(import_template)
    update!(template_attributes(import_template))
  end

  def template_attributes(import_template)
    import_template.attributes.slice(
      "date_col_label", "amount_col_label", "name_col_label",
      "category_col_label", "tags_col_label", "account_col_label",
      "qty_col_label", "ticker_col_label", "price_col_label",
      "entity_type_col_label", "notes_col_label", "currency_col_label",
      "date_format", "signage_convention", "number_format",
      "exchange_operating_mic_col_label",
      "rows_to_skip"
    )
  end

  # What an ImportProfile saves from this import: the settings a template
  # copies, and how the amount column is read, which a template leaves alone.
  def profile_settings
    template_attributes(self).merge(
      attributes.slice("amount_type_strategy", "amount_type_identifier_value", "amount_type_inflow_value")
    )
  end

  # Rows read with the old settings are dropped, since their amounts, signs and
  # dates would be read back with the new ones: the import cannot be published
  # until the configuration step builds them again. Checked under the row lock
  # #publish_later claims with, so settings never change under a running job.
  def apply_profile!(profile)
    unless profile.family_id == family_id && profile.import_type == type
      raise ArgumentError, "Profile must belong to the import's family and be for its type"
    end

    with_lock do
      raise AlreadyClaimedError, "Import can no longer be configured" unless pending? || failed?

      rows.destroy_all
      update!(settings_from_profile(profile))
      forget_parsed_csv
    end
  end

  # Returns date formats that can successfully parse the file's date samples,
  # filtered to dates within reasonable_date_range.
  # Result: array of { label:, format:, preview: } hashes.
  # Subclasses should override #raw_date_samples to provide date strings.
  def valid_date_formats_with_preview
    first_sample = raw_date_samples.find(&:present?)
    return [] if first_sample.blank?

    date_format_options.filter_map do |label, fmt|
      parsed = try_parse_date_sample(first_sample, format: fmt)
      next unless parsed
      next unless self.class.reasonable_date_range.cover?(Date.parse(parsed))

      { label: label, format: fmt, preview: parsed }
    end
  end

  # [label, strptime format] pairs offered by #valid_date_formats_with_preview.
  # Subclasses can override to offer formats only their file type uses.
  def date_format_options
    Family::DATE_FORMATS
  end

  # Returns raw date strings from the import file for format detection/preview.
  # Subclasses should override to extract dates from their specific format.
  def raw_date_samples
    []
  end

  # Attempts to parse a raw date sample with the given strptime format.
  # Returns ISO 8601 date string or nil. Subclasses can override for
  # format-specific normalization (e.g. QIF apostrophe dates).
  def try_parse_date_sample(sample, format:)
    Date.strptime(sample, format).iso8601
  rescue Date::Error, ArgumentError
    nil
  end

  def max_row_count
    10000
  end

  private
    def account_match_encryptor
      key = Rails.application.key_generator.generate_key("import_account_matches", 32)
      ActiveSupport::MessageEncryptor.new(key, serializer: JSON)
    end

    def settings_from_profile(profile)
      profile.settings
    end

    # rows_to_skip decides which line holds the headers, so a changed one makes
    # everything read from the file out of date, and a reload keeps instance
    # variables.
    def forget_parsed_csv
      %i[@parsed_csv @csv_rows @csv_sample @normalized_csv_headers].each do |name|
        remove_instance_variable(name) if instance_variable_defined?(name)
      end
    end

    # A job that never got queued leaves nothing to finish the import, so it
    # goes back to how the claim found it and can be published again. Only
    # if this attempt still owns the claim: a reread or a later publish that
    # took over in the meantime keeps its own.
    def release_publish_claim!(previous, token)
      with_lock do
        update!(**previous, reread_token: nil) if importing? && reread_token == token
      end
    end

    # Hook for import types that also maintain state outside their own rows and
    # entries -- PdfImport records statement reconciliation on entries it did
    # not create, and destroying its own entries does not unwind that. Runs
    # inside revert's transaction, so a failure here rolls the whole revert back.
    def revert_derived_state!
    end

    # Where the record lands once its data is gone. Most imports return to
    # pending with their rows intact, ready to be published again.
    def status_after_revert
      :pending
    end

    # Commit signal for import types whose records hang off the family rather
    # than the import itself (Category/Merchant/Rule imports create no entries
    # or accounts, so the base data_committed? can't see them). import! runs as
    # a single find-or-create-by-name transaction, so once every named row has
    # a matching family record the data committed — or every name already
    # existed, leaving the family in the same end state. Either way the
    # truthful terminal status is complete, not a retryable failed. Rows with
    # blank names carry no stable key, so a file with only blank names yields
    # no signal and stays retryable (the conservative side of the reaper).
    def committed_by_named_records?(scope)
      names = rows.pluck(:name).filter_map { |value| value.to_s.strip.presence }.uniq
      names.any? && (names - scope.where(name: names).pluck(:name)).empty?
    end

    def row_count_exceeded?
      rows_count > max_row_count
    end

    def blank_dates?
      # Account imports may leave the optional balance date blank; only block
      # imports whose row validation already requires a date.
      required_column_keys.include?(:date) && rows.any? { _1.date.blank? }
    end

    def import!
      # no-op, subclasses can implement for customization of algorithm
    end

    def default_row_name
      "Imported item"
    end

    def default_currency
      account&.currency || family.currency
    end

    # Headers tried when a mapped column's cell is blank. Subclasses can narrow them.
    def csv_fallback_headers(_field, *headers)
      headers
    end

    def csv_value(row, label, *aliases)
      return if label.blank?

      [ label, *aliases ].each do |candidate|
        header = header_for(candidate)
        next if header.blank?

        value = row[header]
        return value if value.present?
      end

      nil
    end

    def header_for(candidate)
      return if candidate.blank?

      normalized_csv_headers[normalize_header(candidate)]
    end

    def normalized_csv_headers
      @normalized_csv_headers ||= begin
        grouped_headers = Array(csv_headers)
          .filter_map do |header|
            normalized = normalize_header(header)
            next if normalized.blank?

            [ normalized, header ]
          end
          .group_by(&:first)

        duplicate_headers = grouped_headers.values.filter_map do |headers|
          originals = headers.map(&:last).uniq
          originals if originals.many?
        end

        if duplicate_headers.any?
          errors.add(:base, :duplicate_headers, columns: duplicate_headers.map { |headers| headers.join(", ") }.join("; "))
          raise ActiveRecord::RecordInvalid, self
        end

        grouped_headers.transform_values { |headers| headers.first.last }
      end
    end

    def normalize_header(header)
      header.to_s.strip.downcase.gsub(/\*/, "").gsub(/[\s-]+/, "_")
    end

    def parsed_csv
      return @parsed_csv if defined?(@parsed_csv)

      csv_content = raw_file_str || ""
      if rows_to_skip.to_i > 0
        csv_content = csv_content.lines.drop(rows_to_skip).join
      end

      @parsed_csv = self.class.parse_csv_str(csv_content, col_sep: col_sep)
    end

    # Normalizes a raw CSV numeric string into a plain, parseable decimal string
    # based on the import's configured +number_format+ (thousands delimiter and
    # decimal separator). Returns "" when the value is blank, the format is
    # unknown, or the result is not a valid number.
    #
    # @param value [String, nil] the raw cell value from the CSV
    # @return [String] a normalized number like "1234.56", or "" if invalid
    # parentheses_negative: read accounting notation, "(1,234.56)", as a negative
    # amount. Only pass it for a column that is itself the signed value; magnitude
    # columns (custom-column type strategy, YNAB Inflow/Outflow) stay unsigned.
    def sanitize_number(value, parentheses_negative: false)
      return "" if value.nil?

      format = NUMBER_FORMATS[number_format]
      return "" unless format

      # First, normalize spaces and remove any characters that aren't numbers, delimiters, separators, or minus signs
      sanitized = value.to_s.strip

      # Accounting notation, "(1,234.56)" or "($1,234.56)", means a negative amount
      negative = false
      if parentheses_negative && (wrapped = sanitized.match(/\A[^\d()\-]*\(([^()]*)\)[^\d()\-]*\z/))
        negative = true
        sanitized = wrapped[1].strip
      end

      # Handle French/Scandinavian format specially
      if format[:delimiter] == " "
        # The thousands "space" can be an ASCII space, a non-breaking space
        # (U+00A0) or a narrow no-break space (U+202F) depending on the locale
        # or exporter. Ruby's \s does not match those Unicode spaces, so strip
        # every kind of whitespace via the Unicode property.
        sanitized = sanitized.gsub(/\p{Space}/, "")

        # Strip currency symbols/codes only at the leading/trailing edges (e.g.
        # "€1 234,56" or "1 234,56 kr"). Interior characters are deliberately
        # left in place so a misconfigured US-style value like "1,234.56" keeps
        # its period and is rejected by the numeric guard below, rather than
        # being silently reinterpreted as 1.23456. Digits, the separator, and a
        # minus sign are preserved so signed values and the guard still work.
        edge_junk = /\A[^\d#{Regexp.escape(format[:separator])}\-]+|[^\d#{Regexp.escape(format[:separator])}\-]+\z/
        sanitized = sanitized.gsub(edge_junk, "")
      else
        sanitized = sanitized.gsub(/[^\d#{Regexp.escape(format[:delimiter])}#{Regexp.escape(format[:separator])}\-]/, "")

        # Replace delimiter with empty string
        if format[:delimiter].present?
          sanitized = sanitized.gsub(format[:delimiter], "")
        end
      end

      # Replace separator with period for proper float parsing
      if format[:separator].present?
        sanitized = sanitized.gsub(format[:separator], ".")
      end

      # Return empty string if not a valid number
      unless sanitized =~ /\A-?\d+\.?\d*\z/
        return ""
      end

      sanitized = "-#{sanitized}" if negative && !sanitized.start_with?("-") && !sanitized.to_d.zero?

      sanitized
    end

    def set_default_number_format
      self.number_format ||= "1,234.56" # Default to US/UK format
    end

    def custom_column_import_requires_identifier
      return unless amount_type_strategy == "custom_column"

      if amount_type_inflow_value.blank?
        errors.add(:base, I18n.t("imports.errors.custom_column_requires_inflow"))
      end
    end

    # Common encodings to try when UTF-8 detection fails
    # Windows-1250 is prioritized for Central/Eastern European languages
    COMMON_ENCODINGS = [ "Windows-1250", "Windows-1252", "ISO-8859-1", "ISO-8859-2" ].freeze

    def ensure_utf8_encoding
      # Handle nil or empty string first (before checking if changed)
      return if raw_file_str.nil? || raw_file_str.bytesize == 0

      # Only process if the attribute was changed
      # Use will_save_change_to_attribute? which is safer for binary data
      return unless will_save_change_to_raw_file_str?

      # If already valid UTF-8, nothing to do
      begin
        if raw_file_str.encoding == Encoding::UTF_8 && raw_file_str.valid_encoding?
          return
        end
      rescue ArgumentError
        # raw_file_str might have invalid encoding, continue to detection
      end

      # An upload arrives as binary. Bytes that form valid UTF-8 are UTF-8: text
      # in a single-byte encoding almost never does, while rchardet can misread a
      # mostly-ASCII UTF-8 file (one "®" among plain rows reads as EUC-JP).
      as_utf8 = raw_file_str.dup.force_encoding(Encoding::UTF_8)
      if as_utf8.valid_encoding?
        self.raw_file_str = as_utf8
        return
      end

      # Detect encoding using rchardet
      begin
        require "rchardet"
        detection = CharDet.detect(raw_file_str)
        detected_encoding = detection["encoding"]
        confidence = detection["confidence"]

        # Only convert if we have reasonable confidence in the detection
        if detected_encoding && confidence > 0.75
          # Force encoding and convert to UTF-8
          self.raw_file_str = raw_file_str.force_encoding(detected_encoding).encode("UTF-8", invalid: :replace, undef: :replace)
        else
          # Fallback: try common encodings
          try_common_encodings
        end
      rescue LoadError
        # rchardet not available, fallback to trying common encodings
        try_common_encodings
      rescue ArgumentError, Encoding::CompatibilityError => e
        # Handle encoding errors by falling back to common encodings
        try_common_encodings
      end
    end

    # PostgreSQL text columns cannot store NUL bytes. Strip them after the
    # encoding has been normalized, since UTF-16 input legitimately contains
    # NULs until it is converted to UTF-8.
    def strip_null_bytes_from_raw_file_str
      return if raw_file_str.nil?

      bytes = raw_file_str.b
      return unless bytes.include?("\x00")

      self.raw_file_str = bytes.delete("\x00").force_encoding(raw_file_str.encoding)
    end

    def try_common_encodings
      COMMON_ENCODINGS.each do |encoding|
        begin
          test = raw_file_str.dup.force_encoding(encoding)
          if test.valid_encoding?
            self.raw_file_str = test.encode("UTF-8", invalid: :replace, undef: :replace)
            return
          end
        rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError
          next
        end
      end

      # If nothing worked, force UTF-8 and replace invalid bytes
      self.raw_file_str = raw_file_str.force_encoding("UTF-8").scrub("?")
    end

    def account_belongs_to_family
      return if account.nil?
      return if account.family_id == family_id

      errors.add(:account, "must belong to your family")
    end

    def import_session_belongs_to_family
      return if import_session.nil?
      return if import_session.family_id == family_id

      errors.add(:import_session, "must belong to your family")
    end

    def session_chunk_metadata
      return if import_session.nil?

      errors.add(:sequence, "must be present for import session chunks") if sequence.blank?
      errors.add(:checksum, "must be present for import session chunks") if checksum.blank?
    end

    def session_payloads_are_json_objects
      errors.add(:summary, "must be an object") unless summary.is_a?(Hash)
      errors.add(:error_details, "must be an object") unless error_details.is_a?(Hash)
    end

    def rows_to_skip_within_file_bounds
      return if raw_file_str.blank?
      return if rows_to_skip.to_i == 0

      line_count = raw_file_str.lines.count

      if rows_to_skip.to_i >= line_count
        errors.add(:rows_to_skip, "must be less than the number of lines in the file (#{line_count})")
      end
    end
end
