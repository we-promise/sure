require "csv"

class Assistant::Function::ImportBankStatement < Assistant::Function
  self.ai_feature = :extract_pdf

  class << self
    def name
      "import_bank_statement"
    end

    def description
      <<~INSTRUCTIONS
        Use this to import transactions from a bank statement PDF that has already been uploaded.

        This function will:
        1. Extract transaction data from the PDF using AI
        2. Create a transaction import with the extracted data
        3. Return the import ID and extracted transactions for review

        The PDF must have already been uploaded via the PDF import feature.
        Only use this for PDFs that are identified as bank statements.

        Example:

        ```
        import_bank_statement({
          pdf_import_id: "abc123-def456",
          account_id: "xyz789"
        })
        ```

        If account_id is not provided, you should ask the user which account to import to.

        read_as is optional: leave it out (Auto) unless the user asks for a way. If an earlier
        extraction came out badly, a second one needs its import gone first: the tool's
        draft_already_exists answer says what the user must do (delete it, or revert a published one
        and then delete it).
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "pdf_import_id" ],
      properties: {
        pdf_import_id: {
          type: "string",
          description: "The ID of the PDF import to extract transactions from"
        },
        account_id: {
          type: "string",
          description: "The ID of the account to import transactions into. If not provided, will return available accounts."
        },
        read_as: {
          type: "string",
          enum: PdfImport::READ_AS,
          description: "How to read the PDF: auto (the default), pdf, images, ocr or text."
        }
      }
    )
  end

  def call(params = {})
    if (error = validation_error(params))
      return error
    end

    pdf_import = find_pdf_import(params["pdf_import_id"])
    account = writable_accounts.find_by(id: params["account_id"])

    # A completed job whose response was lost still owns one import. Its retry gets
    # that draft, not a second extraction, even after a worker or Redis restart.
    if (existing = existing_import_result(pdf_import, account))
      return existing
    end

    availability = Ai.availability(:extract_pdf, family:, user:)
    return ai_unavailable(availability) unless availability.available?

    # Two live drafts from one statement could both publish overlapping rows as
    # new transactions. Reuse the waiting draft instead of leaving another one
    # to publish on top of it.
    if (draft = live_draft(pdf_import, account))
      return draft_exists(draft)
    end

    read_as = params["read_as"].presence_in(PdfImport::READ_AS) || "auto"   # omitted is Auto, as the tool says
    reading = Ai::PdfReading.new(file: DocumentFile.new(pdf_import.pdf_file_content, filename: pdf_import.pdf_filename), family:, user:)
    outcome = reading.extract(read_as: read_as.to_sym, start: PdfImport.last_passing_way(account:, model: reading.model&.name))
    result = Ai::Generations::ExtractBankStatement.statement(outcome.value)

    if result[:transactions].blank?
      return {
        success: false,
        error: "no_transactions_found",
        message: "Could not extract any transactions from the bank statement"
      }
    end

    # Create a CSV from extracted transactions
    csv_content = generate_csv(result[:transactions])

    # A row-generation failure must roll the draft back too, or a retry meets an empty
    # draft and can only report draft_already_exists. The draft is checked again under the source
    # import's lock: another call may have created one while this one extracted.
    import = begin
      pdf_import.with_lock do
        account = Account::MutationAccess.lock!(accounts: [ account ], user:, level: Account::MutationAccess::WRITE).fetch(account.id.to_s)
        if (existing = existing_import_result(pdf_import, account))
          return existing
        end

        if (draft = live_draft(pdf_import, account))
          return draft_exists(draft)
        end

        # Stored on the draft so a retry whose response was lost can repeat the check warning.
        # The transactions come from the statement, so the import keeps its privacy.
        created = family.imports.create!(
          type: "TransactionImport",
          account: account,
          account_statement: pdf_import.account_statement,
          raw_file_str: csv_content,
          source_pdf_import_id: pdf_import.id,
          source_import: pdf_import,
          date_col_label: "date",
          amount_col_label: "amount",
          name_col_label: "name",
          category_col_label: "category",
          notes_col_label: "notes",
          date_format: "%Y-%m-%d",
          signage_convention: "inflows_positive",
          extraction_checks: outcome.checks&.to_h
        )

        created.generate_rows_from_csv
        created
      end
    rescue ActiveRecord::RecordNotUnique
      # Two extractions passed the check together; the index makes one the winner.
      pdf_import.reload
      existing = existing_import_result(pdf_import, account)
      return existing if existing
      raise
    end

    {
      success: true,
      import_id: import.id,
      transaction_count: result[:transactions].size,
      transactions_preview: result[:transactions].first(5),
      statement_period: result[:period],
      account_holder: result[:account_holder],
      read_as: outcome.way.to_s,
      checks_passed: outcome.passed?,
      message: "Successfully extracted #{result[:transactions].size} transactions. Import created with ID: #{import.id}. " \
               "#{check_note(outcome.checks)}" \
               "Review and publish when ready."
    }
  rescue Account::MutationAccess::Denied
    { success: false, error: "account_not_found", message: "Account is no longer writable. No import was created.", available_accounts: account_choices }
  rescue Ai::Error::Unavailable => e
    # Model-facing and not localized: the assistant words it for the user.
    { success: false, error: "unavailable", reason: e.reason.to_s, message: "No way to read this PDF is available (#{e.reason})." }
  # Provider messages can quote the statement (an account number, for example), so neither the
  # log nor the model-facing answer carries raw exception text. The correlation id ties the
  # failure to the traced request instead.
  rescue Ai::Error::Base, DocumentFile::Error, Timeout::Error, RuntimeError => e
    Rails.logger.error("ImportBankStatement error: #{e.class.name} (correlation: #{Ai::CallContext.correlation_id})")
    Rails.logger.error(e.backtrace.first(10).join("\n"))
    {
      success: false,
      error: "extraction_failed",
      message: "The statement could not be extracted. Try again or choose another way to read it."
    }
  end

  # The caller's own gates, before any extraction. Ai::ToolJob re-runs this
  # when a later caller tries to join a job already running for the same
  # statement: a changed account, user or import cannot inherit its result.
  def validation_error(params)
    pdf_import = find_pdf_import(params["pdf_import_id"])

    unless pdf_import
      return {
        success: false,
        error: "PDF import not found",
        message: "Could not find a PDF import with ID: #{params["pdf_import_id"]}"
      }
    end

    unless AccountStatement.statement_manager?(user)
      return { success: false, error: "forbidden", message: "You cannot manage bank statements" }
    end

    # The web lets only those who can manage a statement act on its import, and
    # the import made here carries the statement, so the same rule applies.
    statement = pdf_import.account_statement
    if statement && !statement.manageable_by?(user)
      return {
        success: false,
        error: "statement_not_manageable",
        message: "You can view this statement but not import from it"
      }
    end

    unless pdf_import.document_type == "bank_statement"
      return {
        success: false,
        error: "not_bank_statement",
        message: "This PDF is not a bank statement. Document type: #{pdf_import.document_type}",
        available_actions: [ "Use a different PDF that is a bank statement" ]
      }
    end

    # If no account specified, return available accounts
    if params["account_id"].blank?
      return {
        success: false,
        error: "account_required",
        message: "Please specify which account to import transactions into",
        available_accounts: account_choices
      }
    end

    account = writable_accounts.find_by(id: params["account_id"]) if valid_uuid?(params["account_id"])
    return nil if account

    {
      success: false,
      error: "account_not_found",
      message: "No writable account matched that account_id",
      available_accounts: account_choices
    }
  end

  private
    # Same visibility as the web's import page: another member's private
    # statement is not found, so it is neither sent to the model nor echoed back.
    def find_pdf_import(id)
      pdf_import = family.imports.find_by(id: id, type: "PdfImport")
      pdf_import if pdf_import&.viewable_by?(user)
    end

    # The import writes transactions into the account, so the user needs write
    # access to it, as the web requires to publish and the API to create.
    def writable_accounts
      family.accounts.writable_by(user)
    end

    def account_choices
      writable_accounts.visible.depositories.map { |a| { id: a.id, name: a.name } }
    end

    # The refusal every AI gate on this path returns: the router's reason and its message.
    def ai_unavailable(availability)
      { success: false, error: "ai_unavailable", reason: availability.reason.to_s, message: availability.message_for(user) }
    end

    # What the assistant should tell the user about the extraction's checks.
    def check_note(checks)
      if checks.passed? then ""
      elsif checks.failed == [ :balances ]
        "The statement's balances weren't found, so the rows couldn't be checked; ask the user to review them. "
      else "The extraction failed its checks, so some rows may be wrong or missing; tell the user. "
      end
    end

    # A draft that still waits, runs or published rows from this statement for this account.
    def live_draft(pdf_import, account)
      family.imports.where(type: "TransactionImport", source_pdf_import_id: pdf_import.id, account_id: account.id)
            .where("status IN (?) OR EXISTS (SELECT 1 FROM entries WHERE entries.import_id = imports.id)",
                   %w[pending importing complete reverting revert_failed])
            .first
    end

    # The durable answer to a retry whose request ended before the job did. A
    # different account with the same statement is a caller mistake, not a
    # request for the first account's draft.
    def existing_import_result(pdf_import, account)
      derived = pdf_import.derived_import
      return if derived.nil?

      if derived.account_id != account.id
        return {
          success: false,
          error: "account_mismatch",
          import_id: derived.id,
          message: "This statement was already imported for a different account (import #{derived.id}). " \
                   "Call this tool again with that account to get its result."
        }
      end

      # A published, reverting or failed draft still needs the user's attention;
      # only a plain waiting draft is something a retry can simply return.
      return draft_exists(derived) unless derived.pending? && derived.entries.none?

      checks = if derived.extraction_checks.present?
        Ai::Generations::ExtractBankStatement::Checks.from_h(derived.extraction_checks)
      end
      {
        success: true,
        already_imported: true,
        import_id: derived.id,
        transaction_count: derived.rows_count,
        checks_passed: checks&.passed?,
        message: "This statement was already imported (import #{derived.id}); returning the existing draft. " \
                 "#{checks ? check_note(checks) : ""}Review and publish it when ready."
      }
    end

    # What clears the guard: deleting the draft, after reverting it if it published anything.
    # Both need write access to the account.
    def draft_exists(draft)
      step = if draft.complete? || draft.entries.exists?
        "revert import #{draft.id} on the imports page, which removes the transactions it published, then delete it"
      else
        "delete draft import #{draft.id}"
      end
      {
        success: false,
        error: "draft_already_exists",
        import_id: draft.id,
        message: "This statement already has an import for that account (import #{draft.id}). To extract it again, " \
                 "the user must #{step}; that needs write access to the account. Reviewing or publishing it does " \
                 "not allow a second extraction, and read_as alone cannot create another while it exists.",
        available_actions: [ "Ask the user to #{step}, then call this tool again" ]
      }
    end

    def generate_csv(transactions)
      CSV.generate do |csv|
        csv << %w[date amount name category notes]
        transactions.each do |txn|
          csv << [
            txn[:date],
            txn[:amount],
            txn[:name] || txn[:description],
            txn[:category],
            txn[:notes]
          ]
        end
      end
    end
end
