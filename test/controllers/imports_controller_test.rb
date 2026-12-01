require "test_helper"

class ImportsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    ensure_tailwind_build
  end

  # The hole that let a de-selected Amazon account in: the account step was never
  # saved, yet publish ran.
  test "publishing a MoneyMoney import without saved decisions sends the person back" do
    import = money_money_import_without_decisions

    ImportJob.expects(:perform_later).never
    post publish_import_url(import)

    assert_redirected_to import_configuration_url(import)
    assert_match "Decide where each MoneyMoney account goes", flash[:alert]
    assert import.reload.pending?
  end

  test "the import page sends a MoneyMoney import back to its account step" do
    import = money_money_import_without_decisions

    get import_url(import)

    assert_redirected_to import_configuration_url(import)
    assert_match "Decide where each MoneyMoney account goes", flash[:alert]
  end

  test "the success page links the bookings an import could not match" do
    import = @user.family.imports.create!(
      type: "MoneyMoneyImport", status: "complete",
      raw_file_str: { type: "Category", data: { id: "mm-category-1", name: "Essen" } }.to_json
    )
    import.update!(summary: {
      "records" => { "transactions" => { "ambiguous" => 2 } },
      "ambiguous_matches" => [
        { "account" => "Checking", "date" => "2025-06-16", "amount" => "1.0", "name" => "B.O. Lorenzen" }
      ]
    })

    get import_url(import)

    assert_response :success
    assert_select "p", text: /2 bookings could not be matched/
    # The tag is what makes those rows findable after the wizard is gone.
    assert_select "a[href*=?]", "import-match-failure-#{import.id}"
  end

  test "the new import page lists your own recent uploads whose indexing failed" do
    documents = @user.family.family_documents
    documents.create!(filename: "failed-notes.txt", status: "error", uploader: @user, metadata: { "error" => "refused" })
    documents.create!(filename: "old-failure.txt", status: "error", uploader: @user, updated_at: 8.days.ago)
    documents.create!(filename: "ready-notes.txt", status: "ready", uploader: @user)
    documents.create!(filename: "someone-elses.txt", status: "error", uploader: users(:family_member))

    get new_import_url

    assert_response :success
    assert_select "li", text: "failed-notes.txt"
    assert_select "li", text: "old-failure.txt", count: 0
    assert_select "li", text: "ready-notes.txt", count: 0
    assert_select "li", text: "someone-elses.txt", count: 0
  end

  test "gets index" do
    get imports_url

    assert_response :success

    @user.family.imports.ordered.each do |import|
      assert_select "#" + dom_id(import), count: 1
    end
  end

  test "gets new" do
    adapter = mock("vector_store_adapter")
    adapter.stubs(:supported_extensions).returns(%w[.pdf .txt])
    VectorStore::Registry.stubs(:adapter).returns(adapter)
    use_ai_routes

    get new_import_url

    assert_response :success

    assert_select "turbo-frame#modal"
    # The file inputs submit through the auto-submit-form controller rather
    # than an inline onchange handler, which the Content Security Policy blocks.
    assert_select "form[data-turbo-frame=_top][data-controller~=auto-submit-form] input[type=file][data-auto-submit-form-target=auto]", count: 2
    assert_select "input[type=file][onchange]", count: 0
  end

  # DS::Button with an href renders button_to, which POSTs unless given a
  # method. revert only routes PUT, so Try again hit a routing error.
  test "try again on a failed revert PUTs to revert" do
    import = imports(:transaction)
    import.update_columns(status: "revert_failed")
    TransactionImport.any_instance.stubs(uploaded?: true, publishable?: true)

    get import_url(import)

    assert_response :success
    assert_select "form[action=?]", revert_import_path(import) do
      assert_select "input[name=_method][value=put]"
    end
  end

  # POSTing to imports_path is create, which needs import params.
  test "back to imports on an empty import is a link to the imports page" do
    import = imports(:transaction)
    TransactionImport.any_instance.stubs(uploaded?: true, publishable?: true)

    get import_url(import)

    assert_response :success
    assert_select "a[href=?]", imports_path, text: I18n.t("imports.ready.back_to_imports")
    assert_select "form[action=?]", imports_path, count: 0
  end

  test "cancel marks a lost import as failed" do
    import = imports(:transaction)
    import.update_columns(status: "importing", updated_at: 2.hours.ago)

    post cancel_import_path(import)

    assert_redirected_to imports_path
    assert_equal "failed", import.reload.status
    assert_equal Import.lost_error_message, import.error
  end

  test "cancel refuses an import that is not presumed lost" do
    import = imports(:transaction)
    import.update_columns(status: "importing", updated_at: 5.minutes.ago)

    post cancel_import_path(import)

    assert_equal I18n.t("imports.cancel.not_cancellable"), flash[:alert]
    assert_equal "importing", import.reload.status
  end

  test "cannot cancel another family's import" do
    import = imports(:transaction)
    import.update_columns(status: "importing", updated_at: 2.hours.ago)

    sign_in users(:empty)

    post cancel_import_path(import)

    assert_response :not_found
    assert_equal "importing", import.reload.status
  end

  test "shows disabled account-dependent imports when family has no accounts" do
    sign_in users(:empty)

    get new_import_url

    assert_response :success
    assert_select "button", text: "Import accounts"
    assert_select "button", text: "Import transactions", count: 0
    assert_select "button", text: "Import investments", count: 0
    assert_select "button", text: "Import from Mint", count: 1
    assert_select "button", text: "Import from Actual Budget", count: 1
    assert_select "button", text: "Import from Quicken (QIF)", count: 1
    assert_select "button", text: "Import from YNAB", count: 1
    assert_select "span", text: "Import accounts first to unlock this option.", count: 2
    assert_select "div[aria-disabled=true]", count: 2
  end

  test "creates import" do
    assert_difference "Import.count", 1 do
      post imports_url, params: {
        import: {
          type: "TransactionImport"
        }
      }
    end

    assert_redirected_to import_upload_url(Import.all.ordered.first)
  end

  test "dropping a Sure transactions.csv export presets the export sign convention" do
    exported_csv = "#{Family::DataExporter::TRANSACTIONS_CSV_HEADERS.join(",")}\n2024-05-15,Checking Account,42.5,Grocery,,,,USD\n"

    post imports_url, params: {
      import: {
        type: "TransactionImport",
        import_file: Rack::Test::UploadedFile.new(StringIO.new(exported_csv), "text/csv", original_filename: "transactions.csv")
      }
    }

    import = Import.all.ordered.first
    assert_redirected_to import_configuration_url(import)
    assert_equal "inflows_negative", import.signage_convention
    assert_equal "%Y-%m-%d", import.date_format
  end

  test "dropping a CSV with non-ASCII characters presets by header and does not fail" do
    header = Family::DataExporter::TRANSACTIONS_CSV_HEADERS.join(",")
    [ "#{header}\n2024-05-15,Checking Account,42.5,Café,,,,USD\n", "\uFEFFdate,amount,name\n2024-05-15,5,Café\n" ].each do |csv|
      file = Tempfile.new([ "upload", ".csv" ], binmode: true)
      file.write(csv)
      file.rewind

      assert_difference "Import.count", 1 do
        post imports_url, params: {
          import: { type: "TransactionImport", import_file: Rack::Test::UploadedFile.new(file.path, "text/csv") }
        }
      end

      import = Import.all.ordered.first
      assert_redirected_to import_configuration_url(import)
      assert_equal csv.start_with?(header) ? "inflows_negative" : "inflows_positive", import.signage_convention
    ensure
      file&.close!
    end
  end

  test "create with an empty request body redirects back with an alert" do
    assert_no_difference "Import.count" do
      post imports_url
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.missing_upload"), flash[:alert]
  end

  test "create with DocumentImport or SureImport type but no file redirects back with an alert" do
    %w[DocumentImport SureImport].each do |type|
      assert_no_difference "Import.count" do
        post imports_url, params: { import: { type: type } }
      end

      assert_redirected_to new_import_url
      assert_equal I18n.t("imports.create.missing_upload"), flash[:alert]
    end
  end

  test "uploads supported non-pdf document for vector store without creating import" do
    adapter = mock("vector_store_adapter")
    adapter.stubs(:supported_extensions).returns(%w[.csv .pdf])
    VectorStore::Registry.stubs(:adapter).returns(adapter)
    use_ai_routes

    family_document = family_documents(:tax_return)
    Family.any_instance.expects(:upload_document_later).with do |file, uploader:|
      assert_equal "valid.csv", file.original_filename
      assert_equal @user, uploader
      true
    end.returns(family_document)

    assert_no_difference "Import.count" do
      post imports_url, params: {
        import: {
          type: "DocumentImport",
          import_file: file_fixture_upload("imports/valid.csv", "text/csv")
        }
      }
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.document_uploaded"), flash[:notice]
  end

  test "does not report success when the document indexing job is rejected" do
    adapter = mock("vector_store_adapter")
    adapter.stubs(:supported_extensions).returns(%w[.csv .pdf])
    VectorStore::Registry.stubs(:adapter).returns(adapter)
    use_ai_routes
    Family.any_instance.expects(:upload_document_later).returns(false)

    post imports_url, params: {
      import: {
        type: "DocumentImport",
        import_file: file_fixture_upload("imports/valid.csv", "text/csv")
      }
    }

    assert_redirected_to new_import_url
    assert_nil flash[:notice]
    assert_equal I18n.t("imports.create.document_upload_failed"), flash[:alert]
  end

  test "summary renders the import outcome for a pdf import" do
    get summary_import_url(imports(:pdf_with_rows))

    assert_response :success
    assert_select "dialog"
  end

  test "summary is not available for non-pdf imports" do
    get summary_import_url(imports(:transaction))

    assert_response :not_found
  end

  test "uploads pdf document as PdfImport when using DocumentImport option" do
    adapter = mock("vector_store_adapter")
    adapter.stubs(:supported_extensions).returns(%w[.pdf .txt])
    VectorStore::Registry.stubs(:adapter).returns(adapter)
    use_ai_routes

    @user.family.expects(:upload_document_later).never

    assert_difference "Import.count", 1 do
      assert_difference "AccountStatement.count", 1 do
        post imports_url, params: {
          import: {
            type: "DocumentImport",
            import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
          }
        }
      end
    end

    created_import = Import.order(:created_at).last
    assert_equal "PdfImport", created_import.type
    assert_equal AccountStatement.order(:created_at).last, created_import.account_statement
    assert_not created_import.pdf_file.attached?
    assert_redirected_to import_url(created_import)
    assert_equal I18n.t("imports.create.pdf_processing"), flash[:notice]
  end

  test "uploads pdf import through account statement" do
    assert_difference "AccountStatement.count", 1 do
      assert_difference "Import.where(type: 'PdfImport').count", 1 do
        post imports_url, params: {
          import: {
            import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
          }
        }
      end
    end

    statement = AccountStatement.order(:created_at).last
    created_import = PdfImport.order(:created_at).last
    assert_equal statement, created_import.account_statement
    assert_not created_import.pdf_file.attached?
    assert_redirected_to import_url(created_import)
    assert_equal I18n.t("imports.create.pdf_processing"), flash[:notice]
  end

  test "the upload offers Read as, greying out what the route can't do" do
    adapter = mock("vector_store_adapter")
    adapter.stubs(:supported_extensions).returns(%w[.pdf .txt])
    VectorStore::Registry.stubs(:adapter).returns(adapter)
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])

    get new_import_url

    assert_select "select[name='import[read_as]'] option[value=auto]:not([disabled])"
    assert_select "select[name='import[read_as]'] option[value=text]:not([disabled])"
    assert_select "select[name='import[read_as]'] option[value=images][disabled]", text: /needs a vision model/
    assert_select "select[name='import[read_as]'] option[value=ocr][disabled]"
  end

  test "a PDF upload keeps its Read as" do
    use_ai_routes

    post imports_url, params: { import: { import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf"),
                                          read_as: "images" } }

    assert_equal "images", PdfImport.order(:created_at).last.read_as
  end

  test "reads a PDF import again another way" do
    use_ai_routes
    import = imports(:pdf_with_rows)
    PdfImport.any_instance.stubs(:pdf_uploaded?).returns(true)
    PdfImport.any_instance.stubs(:pdf_reading).returns(stub(usable?: true))

    assert_enqueued_with(job: ProcessPdfJob) do
      post reread_import_url(import), params: { import: { read_as: "text" } }
    end

    assert_redirected_to import_url(import)
    assert_equal "text", import.reload.read_as
    assert import.importing?, "claimed until the job reads it again"
  end

  test "reading again needs extract_pdf" do
    use_no_ai
    import = imports(:pdf_with_rows)

    post reread_import_url(import), params: { import: { read_as: "text" } }

    assert_no_enqueued_jobs only: ProcessPdfJob
    assert_nil import.reload.read_as
  end

  test "a reread that could not be queued says the reading was kept, not that it was published" do
    use_ai_routes
    import = imports(:pdf_with_rows)
    PdfImport.any_instance.stubs(:reread!).returns(:enqueue_failed)

    post reread_import_url(import), params: { import: { read_as: "text" } }

    assert_redirected_to import_url(import)
    assert_equal I18n.t("imports.pdf_import.reread.enqueue_failed"), flash[:alert]
  end

  test "a flagged extraction shows its failed checks and asks before publishing" do
    use_ai_routes
    import = imports(:pdf_with_rows)
    import.update!(read_with: "text", extraction_checks: { "passed" => false, "reconciles" => false })
    PdfImport.any_instance.stubs(uploaded?: true, publishable?: true)

    get import_url(import)

    assert_includes response.body, I18n.t("imports.pdf_import.review_flag.title")
    assert_includes response.body, CGI.escapeHTML(I18n.t("imports.pdf_import.review_flag.checks.reconciles"))
    assert_select "[data-turbo-confirm]"
  end

  test "a pdf import offers Stop only while processing, then shows the stopped copy" do
    import = imports(:pdf)
    import.pdf_file.attach(
      io: StringIO.new(file_fixture("imports/sample_bank_statement.pdf").binread),
      filename: "sample_bank_statement.pdf",
      content_type: "application/pdf"
    )
    import.update!(status: :pending)

    get import_url(import)
    assert_select "form[action=?]", pdf_import_ai_processing_path(import), count: 0

    import.update!(status: :importing, claim: "read")
    get import_url(import)
    assert_select "button", text: I18n.t("imports.pdf_import.stop")

    delete pdf_import_ai_processing_path(import)
    follow_redirect!

    assert_response :success
    assert_includes response.body, I18n.t("pdf_imports.ai_processings.destroy.stopped")
  end

  test "a stopped import has a stopped badge on the imports index" do
    import = imports(:pdf)
    import.update!(status: :cancelled)

    get imports_url

    assert_response :success
    assert_includes response.body, I18n.t("imports.table.row.status.cancelled")
  end

  test "guest cannot create statement backed pdf import" do
    sign_in users(:intro_user)

    assert_no_difference [ "AccountStatement.count", "Import.where(type: 'PdfImport').count" ] do
      assert_no_enqueued_jobs only: ProcessPdfJob do
        post imports_url, params: {
          import: {
            import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
          }
        }
      end
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "duplicate pdf import reuses account statement" do
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: nil,
      file: uploaded_file(
        filename: "existing_statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )

    assert_no_difference "AccountStatement.count" do
      assert_difference "Import.where(type: 'PdfImport').count", 1 do
        post imports_url, params: {
          import: {
            import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
          }
        }
      end
    end

    created_import = PdfImport.order(:created_at).last
    assert_equal statement, created_import.account_statement
    assert_redirected_to import_url(created_import)
  end

  test "duplicate pdf import does not enqueue processing twice for reused import" do
    assert_difference "AccountStatement.count", 1 do
      assert_difference "Import.where(type: 'PdfImport').count", 1 do
        assert_enqueued_jobs 1, only: ProcessPdfJob do
          post imports_url, params: {
            import: {
              import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
            }
          }

          post imports_url, params: {
            import: {
              import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
            }
          }
        end
      end
    end

    created_import = PdfImport.order(:created_at).last
    assert_equal "importing", created_import.status
    assert_redirected_to import_url(created_import)
  end

  test "duplicate pdf import for inaccessible statement does not create import" do
    AccountStatement.create_from_upload!(
      family: @user.family,
      account: accounts(:investment),
      file: uploaded_file(
        filename: "existing_statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )

    sign_in users(:family_member)

    assert_no_difference [ "AccountStatement.count", "Import.where(type: 'PdfImport').count" ] do
      post imports_url, params: {
        import: {
          import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
        }
      }
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.duplicate_pdf_unavailable"), flash[:alert]
  end

  test "read only shared user cannot reuse duplicate statement backed pdf import" do
    AccountStatement.create_from_upload!(
      family: @user.family,
      account: accounts(:credit_card),
      file: uploaded_file(
        filename: "existing_statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )

    sign_in users(:family_member)

    assert_no_difference [ "AccountStatement.count", "Import.where(type: 'PdfImport').count" ] do
      assert_no_enqueued_jobs only: ProcessPdfJob do
        post imports_url, params: {
          import: {
            import_file: file_fixture_upload("imports/sample_bank_statement.pdf", "application/pdf")
          }
        }
      end
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.duplicate_pdf_unavailable"), flash[:alert]
  end

  test "setting statement backed pdf import account links source statement" do
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: nil,
      file: uploaded_file(
        filename: "statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )
    pdf_import = PdfImport.create_from_statement!(statement: statement)
    account = accounts(:depository)

    patch import_url(pdf_import), params: { import: { account_id: account.id } }

    assert_redirected_to import_url(pdf_import)
    assert_equal I18n.t("imports.update.account_saved", default: "Account saved."), flash[:notice]
    assert_equal account, pdf_import.reload.account
    assert_equal account, statement.reload.account
  end

  test "read only shared user cannot link source statement through pdf import account update" do
    account = accounts(:credit_card)
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: nil,
      file: uploaded_file(
        filename: "statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )
    pdf_import = PdfImport.create_from_statement!(statement: statement)

    sign_in users(:family_member)
    patch import_url(pdf_import), params: { import: { account_id: account.id } }

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert_nil pdf_import.reload.account
    assert_nil statement.reload.account
  end

  test "user cannot view statement backed pdf import for inaccessible statement" do
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: accounts(:investment),
      file: uploaded_file(
        filename: "statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )
    pdf_import = PdfImport.create_from_statement!(statement: statement)

    sign_in users(:family_member)
    get import_url(pdf_import)

    assert_response :not_found
  end

  test "import pages hide a statement backed pdf import for an inaccessible statement" do
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: accounts(:investment),
      file: uploaded_file(
        filename: "statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )
    pdf_import = PdfImport.create_from_statement!(statement: statement)
    row = pdf_import.rows.create!(source_row_number: 1, date: "01-15-2024", amount: "-42.00", currency: "USD", name: "Statement line")

    sign_in users(:family_member)

    get imports_url
    assert_response :success
    assert_select "#" + dom_id(pdf_import), count: 0
    assert_select "#" + dom_id(imports(:transaction)), count: 1

    get new_import_url
    assert_response :success
    assert_select "a[href='#{import_path(pdf_import)}']", count: 0

    [
      import_row_path(pdf_import, row),
      import_clean_path(pdf_import),
      import_confirm_path(pdf_import),
      import_upload_path(pdf_import),
      import_configuration_path(pdf_import),
      import_qif_category_selection_path(pdf_import)
    ].each do |path|
      get path
      assert_response :not_found, path
    end

    patch import_row_path(pdf_import, row), params: { import_row: { name: "Changed" } }
    assert_response :not_found
    mapping = Import::CategoryMapping.create!(import: pdf_import, key: "Groceries")
    patch import_mapping_path(pdf_import, mapping), params: { import_mapping: { mappable_id: categories(:food_and_drink).id } }
    assert_response :not_found
    assert_equal "Statement line", row.reload.name
    assert_nil mapping.reload.mappable
  end

  test "read only shared user cannot publish statement backed pdf import" do
    account = accounts(:credit_card)
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: account,
      file: uploaded_file(
        filename: "statement.pdf",
        content_type: "application/pdf",
        content: file_fixture("imports/sample_bank_statement.pdf").binread
      )
    )
    pdf_import = PdfImport.create_from_statement!(statement: statement)
    PdfImport.any_instance.expects(:publish_later).never

    sign_in users(:family_member)
    post publish_import_url(pdf_import)

    assert_redirected_to account_url(account)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "a document upload is refused with the router's reason when embed isn't available" do
    use_no_ai

    assert_no_difference "Import.count" do
      post imports_url, params: { import: { type: "DocumentImport", import_file: file_fixture_upload("imports/valid.csv", "text/csv") } }
    end

    assert_redirected_to new_import_url
    assert_equal Ai::Availability.unavailable(:embed, :not_configured).message_for(@user), flash[:alert]
  end

  test "a document upload by a user with AI off sends nothing to the vector store" do
    use_ai_routes
    @user.update!(ai_enabled: false)
    Family.any_instance.expects(:upload_document_later).never

    post imports_url, params: { import: { type: "DocumentImport", import_file: file_fixture_upload("imports/valid.csv", "text/csv") } }

    assert_redirected_to new_import_url
    assert_equal Ai::Availability.unavailable(:embed, :user_disabled).message_for(@user), flash[:alert]
  end

  test "a document upload says no store is configured when the embed route is set but the store can't be built" do
    VectorStore::Registry.stubs(:adapter).returns(nil)
    use_ai_routes

    assert_no_difference "Import.count" do
      post imports_url, params: { import: { type: "DocumentImport", import_file: file_fixture_upload("imports/valid.csv", "text/csv") } }
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.document_provider_not_configured"), flash[:alert]
  end

  test "rejects unsupported document type for DocumentImport option" do
    adapter = mock("vector_store_adapter")
    adapter.stubs(:supported_extensions).returns(%w[.pdf .txt])
    VectorStore::Registry.stubs(:adapter).returns(adapter)
    use_ai_routes

    assert_no_difference "Import.count" do
      post imports_url, params: {
        import: {
          type: "DocumentImport",
          import_file: file_fixture_upload("profile_image.png", "image/png")
        }
      }
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.invalid_document_file_type"), flash[:alert]
  end

  test "rejects an oversized document before queueing its indexing job" do
    adapter = mock("vector_store_adapter")
    adapter.stubs(:supported_extensions).returns(%w[.pdf .txt])
    VectorStore::Registry.stubs(:adapter).returns(adapter)
    use_ai_routes
    file = uploaded_file(filename: "notes.txt", content_type: "text/plain", content: "x")
    File.truncate(file.tempfile.path, Import::MAX_PDF_SIZE + 1)
    Family.any_instance.expects(:upload_document_later).never

    post imports_url, params: { import: { type: "DocumentImport", import_file: file } }

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.document_too_large", max_size: Import::MAX_PDF_SIZE / 1.megabyte), flash[:alert]
  end

  test "publishes import" do
    import = imports(:transaction)

    TransactionImport.any_instance.expects(:publish_later).once

    post publish_import_url(import)

    assert_equal "Your import has started in the background.", flash[:notice]
    assert_redirected_to import_path(import)
  end

  test "a lost publish race is reported without starting a second publish" do
    import = imports(:transaction)
    TransactionImport.any_instance.expects(:publish_later).raises(Import::AlreadyClaimedError)

    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("imports.publish.already_claimed"), flash[:alert]
  end

  test "publishing an import another request already completed is refused" do
    import = imports(:transaction)
    import.update_columns(status: "complete")

    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("imports.publish.already_claimed"), flash[:alert]
  end

  test "a publish that could not be queued is reported as not published" do
    import = imports(:transaction)
    TransactionImport.any_instance.stubs(:publish_later).raises(Import::EnqueueFailedError)

    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("imports.publish.enqueue_failed"), flash[:alert]
  end

  test "a blank row date sends the user back to the clean step with a correction" do
    import = imports(:transaction)
    message = I18n.t("imports.errors.blank_dates")
    TransactionImport.any_instance.stubs(:publish_later).raises(Import::InvalidRowDataError, message)

    post publish_import_url(import)

    assert_redirected_to import_clean_path(import, view: "errors")
    assert_equal message, flash[:alert]
  end

  test "member cannot publish import targeting a read only shared account" do
    import = imports(:transaction)
    import.update!(account: accounts(:credit_card))
    TransactionImport.any_instance.expects(:publish_later).never

    sign_in users(:family_member)
    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "member cannot publish import with account mapping to an unshared account" do
    import = imports(:transaction)
    import.mappings.create!(type: "Import::AccountMapping", key: "Brokerage", mappable: accounts(:investment))
    TransactionImport.any_instance.expects(:publish_later).never

    sign_in users(:family_member)
    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "member can publish import targeting a full control shared account" do
    import = imports(:transaction)
    import.update!(account: accounts(:depository))
    import.mappings.create!(type: "Import::AccountMapping", key: "Checking", mappable: accounts(:depository))
    TransactionImport.any_instance.expects(:publish_later).once

    sign_in users(:family_member)
    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("imports.publish.started"), flash[:notice]
  end

  test "member cannot revert import whose entries are in a read only shared account" do
    import = imports(:transaction)
    import.update!(status: :complete)
    entries(:transaction).update!(import: import, account: accounts(:credit_card))
    TransactionImport.any_instance.expects(:revert_later).never

    sign_in users(:family_member)
    put revert_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "member cannot delete import whose entries are in a read only shared account" do
    import = imports(:transaction)
    import.update!(status: :failed)
    entries(:transaction).update!(import: import, account: accounts(:credit_card))

    sign_in users(:family_member)
    assert_no_difference([ "Import.count", "Entry.count" ]) do
      delete import_url(import)
    end

    assert_redirected_to import_path(import)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "only someone who can write to the accounts an import created can revert or delete it" do
    creator = users(:family_member)
    other = users(:family_admin)
    families(:dylan_family).update!(default_account_sharing: "private")
    sign_in creator
    import = qif_import_with_embedded_account("Creator's private savings")
    publish_as_job(import)
    account = import.reload.accounts.sole
    assert_equal creator, account.owner
    assert_not account.shared_with?(other)

    sign_in other
    assert_no_difference([ "Import.count", "Account.count", "Entry.count" ]) do
      perform_enqueued_jobs(only: RevertImportJob) { put revert_import_url(import) }
      assert_redirected_to import_path(import)
      assert_equal I18n.t("accounts.not_authorized"), flash[:alert]

      delete import_url(import)
      assert_redirected_to import_path(import)
      assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    end
    assert import.reload.complete?

    sign_in creator
    assert_difference("Account.count", -1) do
      perform_enqueued_jobs(only: RevertImportJob) { put revert_import_url(import) }
    end
    assert import.reload.pending?
  end

  test "only someone who can write to the accounts a failed import created can publish it again" do
    creator = users(:family_member)
    families(:dylan_family).update!(default_account_sharing: "private")
    Security::Resolver.any_instance.stubs(:resolve).returns(securities(:aapl))
    import = trade_import_with_account("Creator's private brokerage", user: creator)

    # The trades commit, then queueing the sync fails, which fails the import.
    Family.any_instance.stubs(:sync_later).raises(StandardError, "queue down")
    ImportJob.perform_now(import, publisher_id: creator.id)
    assert import.reload.failed?
    assert_equal 1, import.accounts.sole.trades.count
    Family.any_instance.unstub(:sync_later)

    sign_in users(:family_admin)
    assert_no_difference([ "Account.count", "Entry.count", "Trade.count" ]) do
      perform_enqueued_jobs(only: ImportJob) { post publish_import_url(import) }
    end

    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert import.reload.failed?
  end

  test "an import writes nothing when its publisher loses write access before it runs" do
    member = users(:family_member)
    account = accounts(:depository)
    sign_in member

    [ nil, "read_only" ].each do |permission|
      account.unshare_with!(member)
      account.share_with!(member, permission: "full_control")
      import = csv_import_with_account(account.name, user: member)
      assert_equal account, import.mappings.accounts.sole.mappable
      post publish_import_url(import)
      assert_equal I18n.t("imports.publish.started"), flash[:notice]
      account.unshare_with!(member)
      account.share_with!(member, permission: permission) if permission
      Current.reset

      assert_no_difference([ "Account.count", "Entry.count" ]) { perform_enqueued_jobs(only: ImportJob) }
      assert import.reload.failed?
      assert_match "no longer have write access", import.error
    end
  end

  test "undoing an import removes nothing when the person who asked loses write access before it runs" do
    member = users(:family_member)
    account = accounts(:depository)
    sign_in member
    import = csv_import_with_account(account.name, user: member)
    publish_as_job(import)
    put revert_import_url(import)
    assert import.reload.reverting?
    account.unshare_with!(member)
    Current.reset

    assert_no_difference("Entry.count") { perform_enqueued_jobs(only: RevertImportJob) }
    assert import.reload.revert_failed?
    assert_match "no longer have write access", import.error
  end

  test "member cannot publish QIF import whose embedded account matches a read only shared account" do
    import = qif_import_with_embedded_account(accounts(:credit_card).name)
    QifImport.any_instance.expects(:publish_later).never

    sign_in users(:family_member)
    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "refusing an import action from a page's button shows why" do
    import = qif_import_with_embedded_account(accounts(:credit_card).name)
    sign_in users(:family_member)

    # The Accept header Turbo sends with a form, which lists its own format first.
    post publish_import_url(import), headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml" }

    assert_redirected_to import_path(import)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
  end

  test "a QIF account name that only a hidden account has is imported like an unknown one" do
    sign_in users(:family_member)
    hidden = accounts(:investment)

    outcomes = [ hidden.name, "Brand New QIF Account" ].map do |name|
      import = qif_import_with_embedded_account(name)

      assert_no_difference -> { hidden.entries.count } do
        assert_difference("Account.count", 1) do
          perform_enqueued_jobs(only: ImportJob) { post publish_import_url(import) }
        end
      end

      assert_redirected_to import_path(import)
      account = import.reload.accounts.sole
      assert_equal name, account.name
      assert_not_equal hidden, account
      assert_equal 1, account.entries.where(entryable_type: "Transaction").count
      [ import.status, flash[:notice], flash[:alert] ]
    end

    assert_equal outcomes.first, outcomes.second
    assert_equal "complete", outcomes.first.first
  end

  test "an account a member's import creates is theirs, and their next import uses it" do
    member = users(:family_member)
    sign_in member

    %w[private shared].each do |sharing|
      families(:dylan_family).update!(default_account_sharing: sharing)

      { "QIF" => :qif_import_with_embedded_account, "CSV" => :csv_import_with_account }.each do |kind, build|
        name = "#{sharing} #{kind} savings"
        imports = 2.times.map do
          send(build, name, user: member).tap { |import| publish_as_job(import) }
        end

        account = families(:dylan_family).accounts.where(name: name).sole
        assert_equal member, account.owner
        assert_equal imports.map(&:id).sort, account.entries.where(entryable_type: "Transaction").pluck(:import_id).sort
        assert_equal sharing == "shared", users(:family_admin).accessible_accounts.exists?(account.id)
      end
    end
  end

  test "a member's transactions import uses the accounts their accounts import created" do
    member = users(:family_member)
    sign_in member

    %w[private shared].each do |sharing|
      families(:dylan_family).update!(default_account_sharing: sharing)
      name = "#{sharing} imported checking"
      accounts_import = families(:dylan_family).imports.create!(
        type: "AccountImport", raw_file_str: "type,name,balance,currency\ndepository,#{name},100.00,USD",
        entity_type_col_label: "type", name_col_label: "name", amount_col_label: "balance", currency_col_label: "currency", date_format: "%Y-%m-%d"
      )
      accounts_import.generate_rows_from_csv
      accounts_import.reload.sync_mappings
      accounts_import.mappings.account_types.sole.update!(value: "Depository")

      publish_as_job(accounts_import)
      transactions_import = csv_import_with_account(name, user: member)
      publish_as_job(transactions_import)

      account = families(:dylan_family).accounts.where(name: name).sole
      assert_equal member, account.owner
      assert account.entries.exists?(import: transactions_import)
      assert_equal sharing == "shared", users(:family_admin).accessible_accounts.exists?(account.id)
    end
  end

  test "an import stops when its publisher leaves the family before it creates accounts" do
    member = users(:family_member)
    sign_in member

    [ :qif_import_with_embedded_account, :csv_import_with_account ].each do |build|
      import = send(build, "Left behind #{build}", user: member)
      post publish_import_url(import)
      job = enqueued_jobs.reverse.find { |enqueued| enqueued["job_class"] == "ImportJob" }

      assert_no_difference([ "Account.count", "Entry.count" ]) do
        ImportJob.perform_now(import.reload, publish_token: job["arguments"].last["publish_token"], publisher_id: SecureRandom.uuid)
      end
      assert import.reload.failed?
      assert_match "no longer in the family", import.error
    end
  end

  test "a QIF account name is matched to the account the publisher can write to" do
    accounts(:investment).update!(name: accounts(:depository).name)
    import = qif_import_with_embedded_account(accounts(:depository).name)
    sign_in users(:family_member)

    assert_no_difference "Account.count" do
      assert_no_difference -> { accounts(:investment).entries.count } do
        perform_enqueued_jobs(only: ImportJob) { post publish_import_url(import) }
      end
    end

    assert accounts(:depository).entries.exists?(import: import)
  end

  test "a stale save while a QIF import is queued can't send it to a hidden account" do
    sign_in users(:family_member)
    hidden = accounts(:investment)
    import = qif_import_with_embedded_account(hidden.name)
    stale = QifImport.find(import.id)

    post publish_import_url(import)
    stale.column_mappings = stale.column_mappings.merge("qif_selected_categories" => [])
    stale.save!(validate: false)
    Current.reset

    assert_no_difference -> { hidden.entries.count } do
      perform_enqueued_jobs(only: ImportJob)
    end
    assert_equal "complete", import.reload.status, import.error
    assert_equal users(:family_member), import.accounts.sole.owner
  end

  test "two queued QIF imports naming the same new account share it" do
    sign_in users(:family_member)
    imports = 2.times.map { qif_import_with_embedded_account("New shared name") }
    imports.each { |import| post publish_import_url(import) }
    Current.reset
    perform_enqueued_jobs(only: ImportJob)

    account = families(:dylan_family).accounts.where(name: "New shared name").sole
    imports.each do |import|
      assert_equal "complete", import.reload.status, import.error
      assert account.entries.exists?(import: import)
    end
  end

  test "publishing a QIF file takes the same account queries however many accounts it names" do
    counts = [ 1, 6 ].map do |size|
      import = qif_import_with_embedded_account("New QIF account")
      extra = Array.new(size - 1) { |index| "!Account\nNExtra account #{index}\nTBank\n^\n" }.join
      import.update_columns(raw_file_str: extra + import.raw_file_str)
      import = QifImport.find(import.id)
      assert_equal size, import.qif_accounts.size

      queries = 0
      counter = ->(*, payload) { queries += 1 if payload[:sql].include?('FROM "accounts"') }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        import.publish_later(user: users(:family_member))
      end
      queries
    end

    assert_equal counts.first, counts.second
  end

  test "a QIF account name that two writable accounts have stops the import" do
    member = users(:family_member)
    sign_in member
    first = accounts(:depository)
    second = first.dup.tap { |copy| copy.update!(accountable: Depository.new, owner: member) }
    accounts(:investment).update!(name: first.name)
    import = qif_import_with_embedded_account(first.name)

    assert_no_difference [ "Account.count", "Entry.count" ] do
      perform_enqueued_jobs(only: ImportJob) { post publish_import_url(import) }
    end
    assert_match "more than one account named", flash[:alert]
    assert import.reload.pending?

    # Accounts their other imports create while this one waits count too.
    name = first.name
    [ first, second ].each { |account| account.update!(name: "Other") }
    post publish_import_url(import)
    [ first, second ].each { |account| account.update!(name: name, owner: member, import: imports(:account)) }
    Current.reset
    assert_no_difference([ "Account.count", "Entry.count" ]) { perform_enqueued_jobs(only: ImportJob) }
    assert import.reload.failed?
    assert_match "more than one account named", import.error
  end

  test "a queued QIF import doesn't write into an account that gets shared after it was published" do
    member = users(:family_member)
    hidden = accounts(:investment)
    sign_in member
    import = qif_import_with_embedded_account(hidden.name)
    post publish_import_url(import)
    hidden.share_with!(member, permission: "full_control")
    Current.reset

    assert_no_difference(-> { hidden.entries.count }) { perform_enqueued_jobs(only: ImportJob) }
    assert_equal "complete", import.reload.status, import.error
    assert_equal member, import.accounts.sole.owner
  end

  test "a queued import can't add categories or tags once its publisher is a guest" do
    member = users(:family_member)
    account = accounts(:depository)
    sign_in member

    [ "New tag", "" ].each do |tag|
      import = families(:dylan_family).imports.create!(
        type: "TransactionImport", account: account, raw_file_str: "date,amount,name,tags\n2024-01-01,-10.00,Guest #{tag},#{tag}",
        date_col_label: "date", amount_col_label: "amount", name_col_label: "name", tags_col_label: "tags", date_format: "%Y-%m-%d"
      )
      import.generate_rows_from_csv
      import.reload.sync_mappings(user: member)
      post publish_import_url(import)
      member.update_columns(role: "guest")
      Current.reset

      assert_no_difference("Tag.count") { perform_enqueued_jobs(only: ImportJob) }
      assert_equal (tag.present? ? "failed" : "complete"), import.reload.status, import.error
      member.update_columns(role: "member")
    end
  end

  test "a queued QIF import stops when its publisher loses write access to an account it matched" do
    member = users(:family_member)
    account = accounts(:depository)
    sign_in member

    [ nil, "read_only" ].product([ false, true ]).each do |permission, replacement|
      account.unshare_with!(member)
      account.share_with!(member, permission: "full_control")
      import = qif_import_with_embedded_account(account.name)
      post publish_import_url(import)
      account.unshare_with!(member)
      account.share_with!(member, permission: permission) if permission
      namesake = account.dup.tap { |copy| copy.update!(accountable: Depository.new, owner: member) } if replacement
      Current.reset

      assert_no_difference([ "Account.count", "Entry.count" ]) { perform_enqueued_jobs(only: ImportJob) }
      assert import.reload.failed?
      assert_match "no longer have write access", import.error
      namesake&.destroy!
    end
  end

  test "a queued QIF import keeps the account it matched when names change" do
    member = users(:family_member)
    account = accounts(:depository)
    name = account.name
    sign_in member

    # The new account with the old name is theirs, or one they can only read.
    [ member, users(:family_admin) ].each do |namesake_owner|
      account.update!(name: name)
      import = qif_import_with_embedded_account(name)
      post publish_import_url(import)
      account.update!(name: "Renamed")
      namesake = account.dup.tap { |copy| copy.update!(name: name, accountable: Depository.new, owner: namesake_owner) }
      namesake.share_with!(member, permission: "read_only") unless namesake_owner == member
      Current.reset

      assert_no_difference("Account.count") { perform_enqueued_jobs(only: ImportJob) }
      assert_equal "complete", import.reload.status, import.error
      assert account.entries.exists?(import: import)
      assert_empty namesake.entries.where(import: import)
      namesake.destroy!
    end
  end

  test "a queued QIF import keeps two accounts apart when one takes the other's name" do
    member = users(:family_member)
    sign_in member

    # Whichever the file lists first, or with the old one chosen for the rows
    # that name no account.
    [ [ "Old Ledger", "New Ledger" ], [ "New Ledger", "Old Ledger" ], [ nil, "New Ledger" ] ].each do |names|
      old = accounts(:depository).dup.tap { |copy| copy.update!(name: "Old Ledger", accountable: Depository.new, owner: member, import: imports(:account)) }
      import = qif_import_with_embedded_account("New Ledger")
      file = names.map { |name| "#{"!Account\nN#{name}\nTBank\n^\n" if name}!Type:Bank\nD1/ 1'24\nT-25.00\nPFrom #{name || "Old Ledger"}\n^\n" }.join
      import.update!(raw_file_str: file, account: (old unless names.first))
      import.generate_rows_from_csv
      post publish_import_url(import)
      old.update!(name: "New Ledger")
      Current.reset

      assert_difference("Account.count", 1) { perform_enqueued_jobs(only: ImportJob) }
      assert_equal "complete", import.reload.status, import.error
      assert_equal [ "From Old Ledger" ], old.entries.where(import: import).pluck(:name)
      created = import.accounts.sole
      assert_equal [ "From New Ledger" ], created.entries.where(import: import).pluck(:name)
      [ old, created ].each(&:destroy!)
    end
  end

  test "a failed job's log doesn't name the accounts a QIF import matched" do
    log = StringIO.new
    logger = ActiveJob::Base.logger
    ActiveJob::Base.logger = ActiveSupport::Logger.new(log)
    name = accounts(:depository).name
    post publish_import_url(qif_import_with_embedded_account(name))

    # What Sidekiq logs when a job raises: all of its arguments.
    config = Sidekiq::Config.new
    config.logger = Sidekiq::Logger.new(log, level: :info, formatter: Sidekiq::Logger::Formatters::Pretty.new)
    job = enqueued_jobs.find { |enqueued| enqueued["job_class"] == "ImportJob" }.slice("job_class", "arguments")
    Sidekiq::Config::ERROR_HANDLER.call(RuntimeError.new("Connection lost"), { context: "Job raised exception", job: job }, config)

    assert_match "Enqueued ImportJob", log.string
    assert_match(/Job raised exception.*publisher_id/, log.string)
    assert_no_match name, log.string
  ensure
    ActiveJob::Base.logger = logger
  end

  test "a published QIF import can be deleted after one of its accounts is gone" do
    account = accounts(:depository).dup.tap { |copy| copy.update!(name: "Closed QIF Account", accountable: Depository.new) }
    import = qif_import_with_embedded_account(account.name)
    perform_enqueued_jobs(only: ImportJob) { post publish_import_url(import) }
    assert account.entries.exists?(import: import)
    account.destroy!

    delete import_url(import)

    assert_redirected_to imports_path
    assert_not Import.exists?(import.id)
  end

  test "member can delete a pending QIF import that names a hidden account" do
    import = qif_import_with_embedded_account(accounts(:investment).name)
    sign_in users(:family_member)

    delete import_url(import)

    assert_redirected_to imports_path
    assert_not Import.exists?(import.id)
  end

  test "member can publish QIF import whose embedded account is new" do
    import = qif_import_with_embedded_account("Brand New QIF Account")
    QifImport.any_instance.expects(:publish_later).once

    sign_in users(:family_member)
    post publish_import_url(import)

    assert_redirected_to import_path(import)
    assert_equal I18n.t("imports.publish.started"), flash[:notice]
  end

  test "destroys import" do
    import = imports(:transaction)

    assert_difference "Import.count", -1 do
      delete import_url(import)
    end

    assert_redirected_to imports_path
  end

  test "respects SURE_IMPORT_MAX_NDJSON_SIZE_MB when creating Sure import (#3010)" do
    configured_limit = 2.megabytes
    SureImport.stubs(:max_ndjson_size).returns(configured_limit)

    oversized_file = Rack::Test::UploadedFile.new(
      StringIO.new("x" * (configured_limit + 1)),
      "application/x-ndjson",
      original_filename: "all.ndjson"
    )

    assert_no_difference "Import.count" do
      post imports_url, params: {
        import: {
          type: "SureImport",
          import_file: oversized_file
        }
      }
    end

    assert_redirected_to new_import_url
    assert_equal I18n.t("imports.create.file_too_large", max_size: configured_limit / 1.megabyte), flash[:alert]
  end

  test "shows a friendly warning when a Sure import's transactions reference merchants missing from the export (#3113)" do
    import = @user.family.imports.create!(type: "SureImport")
    ndjson = [
      { type: "Account", data: {
        id: "account-1", name: "Old Export Checking", balance: "1000.00", currency: "USD",
        accountable_type: "Depository", accountable: { subtype: "checking" }
      } },
      { type: "Transaction", data: {
        id: "transaction-1", account_id: "account-1", merchant_id: "merchant-never-exported",
        date: "2024-01-15", amount: "42.50", name: "Amazon purchase", currency: "USD"
      } }
    ].map(&:to_json).join("\n")
    import.ndjson_file.attach(io: StringIO.new(ndjson), filename: "all.ndjson", content_type: "application/x-ndjson")
    import.sync_ndjson_rows_count!

    get import_url(import)

    assert_response :success
    assert_includes response.body, I18n.t("imports.ready.missing_merchant_warning_title")
  end

  test "does not show the missing merchant warning for a Sure import with no unresolved merchant references" do
    import = @user.family.imports.create!(type: "SureImport")
    ndjson = [
      { type: "Account", data: {
        id: "account-1", name: "Clean Export Checking", balance: "1000.00", currency: "USD",
        accountable_type: "Depository", accountable: { subtype: "checking" }
      } }
    ].map(&:to_json).join("\n")
    import.ndjson_file.attach(io: StringIO.new(ndjson), filename: "all.ndjson", content_type: "application/x-ndjson")
    import.sync_ndjson_rows_count!

    get import_url(import)

    assert_response :success
    assert_not_includes response.body, I18n.t("imports.ready.missing_merchant_warning_title")
  end

  test "explains that unnamed recurring transactions with a missing merchant will be skipped" do
    import = @user.family.imports.create!(type: "SureImport")
    ndjson = [
      { type: "Account", data: {
        id: "account-1", name: "Checking", balance: "1000.00", currency: "USD",
        accountable_type: "Depository", accountable: { subtype: "checking" }
      } },
      { type: "RecurringTransaction", data: {
        id: "recurring-1", account_id: "account-1", merchant_id: "merchant-never-exported",
        amount: "11.99", currency: "USD", expected_day_of_month: 28,
        last_occurrence_date: "2026-08-28", next_expected_date: "2026-09-28"
      } }
    ].map(&:to_json).join("\n")
    import.ndjson_file.attach(io: StringIO.new(ndjson), filename: "all.ndjson", content_type: "application/x-ndjson")
    import.sync_ndjson_rows_count!

    get import_url(import)

    assert_response :success
    assert_includes response.body, I18n.t("imports.ready.missing_merchant_warning_title")
    assert_includes response.body, I18n.t("imports.ready.skipped_recurring_description", count: 1).squish
    assert_not_includes response.body, "merchant reference in this file"
  end

  test "shows a friendly notice when a Sure import reuses existing categories, tags or merchants by name (#3113)" do
    @user.family.categories.create!(name: "Groceries", color: "#407706", lucide_icon: "shopping-basket")
    import = @user.family.imports.create!(type: "SureImport")
    ndjson = [
      { type: "Category", data: { id: "category-1", name: "Groceries" } }
    ].map(&:to_json).join("\n")
    import.ndjson_file.attach(io: StringIO.new(ndjson), filename: "all.ndjson", content_type: "application/x-ndjson")
    import.sync_ndjson_rows_count!

    get import_url(import)

    assert_response :success
    assert_includes response.body, I18n.t("imports.ready.reused_taxonomy_notice_title")
  end

  test "does not show the reused taxonomy notice for a Sure import with no name collisions" do
    import = @user.family.imports.create!(type: "SureImport")
    ndjson = [
      { type: "Category", data: { id: "category-1", name: "A Brand New Category Name" } }
    ].map(&:to_json).join("\n")
    import.ndjson_file.attach(io: StringIO.new(ndjson), filename: "all.ndjson", content_type: "application/x-ndjson")
    import.sync_ndjson_rows_count!

    get import_url(import)

    assert_response :success
    assert_not_includes response.body, I18n.t("imports.ready.reused_taxonomy_notice_title")
  end

  test "shows the differences when an existing provider merchant differs from the Sure import file" do
    ProviderMerchant.create!(name: "AMZN MKTP", source: "plaid", website_url: "https://amazon.com")
    import = @user.family.imports.create!(type: "SureImport")
    ndjson = [
      { type: "Account", data: {
        id: "account-1", name: "Checking", balance: "1000.00", currency: "USD",
        accountable_type: "Depository", accountable: { subtype: "checking" }
      } },
      { type: "ProviderMerchant", data: { id: "pm-1", name: "AMZN MKTP", source: "plaid", website_url: "https://amazon.co.uk" } }
    ].map(&:to_json).join("\n")
    import.ndjson_file.attach(io: StringIO.new(ndjson), filename: "all.ndjson", content_type: "application/x-ndjson")
    import.sync_ndjson_rows_count!

    get import_url(import)

    assert_response :success
    assert_includes response.body, I18n.t("imports.ready.provider_merchant_diff_title")
    assert_includes response.body, "AMZN MKTP"
    assert_includes response.body, "keeping https://amazon.com, file has https://amazon.co.uk"
  end

  test "does not show the provider merchant differences notice without a difference" do
    import = @user.family.imports.create!(type: "SureImport")
    ndjson = [
      { type: "Account", data: {
        id: "account-1", name: "Checking", balance: "1000.00", currency: "USD",
        accountable_type: "Depository", accountable: { subtype: "checking" }
      } }
    ].map(&:to_json).join("\n")
    import.ndjson_file.attach(io: StringIO.new(ndjson), filename: "all.ndjson", content_type: "application/x-ndjson")
    import.sync_ndjson_rows_count!

    get import_url(import)

    assert_response :success
    assert_not_includes response.body, I18n.t("imports.ready.provider_merchant_diff_title")
  end

  test "import ready notices use singular and plural wording" do
    {
      "imports.ready.missing_merchant_warning_description" => [ "1 merchant reference in this file", "2 merchant references in this file" ],
      "imports.ready.reused_taxonomy_notice_description" => [ "1 category, tag or merchant", "2 categories, tags or merchants" ],
      "imports.ready.provider_merchant_diff_description" => [ "1 merchant in this file", "2 merchants in this file" ]
    }.each do |key, (singular, plural)|
      assert_includes I18n.t(key, count: 1), singular
      assert_includes I18n.t(key, count: 2), plural
    end
  end

  test "PDF import account select does not leak unshared family accounts (#1803)" do
    sign_in users(:family_member)
    pdf_import = imports(:pdf_with_rows)
    # The fixture has no attached pdf_file and no statement, so
    # ImportsController#show would redirect to the upload page. The
    # partial under test only renders for an uploaded PDF — stub the
    # state so we exercise the actual account-select scoping path.
    PdfImport.any_instance.stubs(:pdf_uploaded?).returns(true)

    get import_url(pdf_import)

    assert_response :success
    assert_select 'select[name="import[account_id]"] option', text: "Checking Account"
    assert_select 'select[name="import[account_id]"] option', text: "Collectable Account", count: 0
    assert_select 'select[name="import[account_id]"] option', text: "IOU (personal debt to friend)", count: 0
    assert_select 'select[name="import[account_id]"] option', text: "Plaid Depository Account", count: 0
  end

  test "a reread whose import param isn't a form is refused, not an error" do
    use_ai_routes
    import = imports(:pdf_with_rows)

    post reread_import_url(import), params: { import: "text" }

    assert_redirected_to import_url(import)
    assert_equal I18n.t("imports.pdf_import.reread.not_allowed"), flash[:alert]
  end

  private
    # The job runs outside the request, without a current user.
    def publish_as_job(import)
      post publish_import_url(import)
      Current.reset
      perform_enqueued_jobs(only: ImportJob)
      assert_equal "complete", import.reload.status, import.error
    end

    def csv_import_with_account(name, user:)
      import = families(:dylan_family).imports.create!(
        type: "TransactionImport", raw_file_str: "date,amount,name,account\n2024-01-01,-10.00,Test #{SecureRandom.hex(4)},#{name}",
        date_col_label: "date", amount_col_label: "amount", name_col_label: "name", account_col_label: "account", date_format: "%Y-%m-%d"
      )
      import.generate_rows_from_csv
      import.reload.sync_mappings(user: user)
      import
    end

    def trade_import_with_account(name, user:)
      import = families(:dylan_family).imports.create!(
        type: "TradeImport", raw_file_str: "date,ticker,qty,price,account\n2024-01-01,AAPL,10,150.00,#{name}",
        date_col_label: "date", ticker_col_label: "ticker", qty_col_label: "qty", price_col_label: "price",
        account_col_label: "account", date_format: "%Y-%m-%d"
      )
      import.generate_rows_from_csv
      import.reload.sync_mappings(user: user)
      import
    end

    def qif_import_with_embedded_account(name, user: nil)
      import = QifImport.create!(family: families(:dylan_family))
      import.update!(raw_file_str: <<~QIF)
        !Account
        N#{name}
        TBank
        ^
        !Type:Bank
        D1/ 1'24
        U-25.00
        T-25.00
        PCoffee Shop
        ^
      QIF
      import.generate_rows_from_csv
      import.reload
    end

  private

    def money_money_import_without_decisions
      record = {
        type: "Account",
        data: {
          id: "mm-account-1", name: "Amazon Oluf normal", currency: "EUR",
          balance: "0.0", cash_balance: "0.0", accountable_type: "Depository",
          accountable: {}, iban: nil, account_number: nil, bic: nil,
          institution_name: nil, notes: nil, status: "active"
        }
      }
      import = @user.family.imports.create!(
        type: "MoneyMoneyImport", status: "pending", raw_file_str: record.to_json
      )
      import.prepare_account_mappings!
      import
    end
end
