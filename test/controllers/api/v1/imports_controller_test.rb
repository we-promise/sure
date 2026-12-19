# frozen_string_literal: true

require "test_helper"

class Api::V1::ImportsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @account = accounts(:depository)
    @import = imports(:transaction)

    @user.api_keys.active.destroy_all

    @api_key = ApiKey.create!(
      user: @user,
      name: "Test Read-Write Key",
      scopes: [ "read_write" ],
      display_key: "test_rw_#{SecureRandom.hex(8)}",
      source: "web"
    )

    @read_only_api_key = ApiKey.create!(
      user: @user,
      name: "Test Read-Only Key",
      scopes: [ "read" ],
      display_key: "test_ro_#{SecureRandom.hex(8)}",
      source: "mobile"
    )

    Redis.new.del("api_rate_limit:#{@api_key.id}")
    Redis.new.del("api_rate_limit:#{@read_only_api_key.id}")

    @diagnostic_category_name = "Diagnostic Groceries #{SecureRandom.hex(4)}"
    @diagnostic_import = @family.imports.create!(
      type: "TransactionImport",
      status: "pending",
      account: @account,
      raw_file_str: "date,amount,name,category,tags\n01/15/2024,-10.00,Grocery Run,#{@diagnostic_category_name},Food|Weekly",
      date_col_label: "date",
      amount_col_label: "amount",
      name_col_label: "name",
      category_col_label: "category",
      tags_col_label: "tags"
    )
    @diagnostic_row = @diagnostic_import.rows.create!(
      source_row_number: 7,
      date: "01/15/2024",
      amount: "-10.00",
      currency: "USD",
      name: "Grocery Run",
      category: @diagnostic_category_name,
      entity_type: "checking",
      tags: "Food|Weekly"
    )
    @invalid_diagnostic_row = @diagnostic_import.rows.build(
      source_row_number: 8,
      date: "not-a-date",
      amount: "not-a-number",
      currency: "BAD",
      name: "Bad Row"
    )
    @invalid_diagnostic_row.save!(validate: false)

    @diagnostic_category = @family.categories.create!(
      name: @diagnostic_category_name,
      color: "#407706",
      lucide_icon: "shopping-basket"
    )
    Import::CategoryMapping.create!(
      import: @diagnostic_import,
      key: @diagnostic_category_name,
      mappable: @diagnostic_category
    )
    Import::AccountTypeMapping.create!(
      import: @diagnostic_import,
      key: "checking",
      value: "Depository"
    )
  end

  test "refuses to create a Monarch import" do
    assert_no_difference -> { @family.imports.count } do
      post api_v1_imports_url,
        params: { type: "MonarchImport", raw_file_content: "Date,Balance,Account\n2024-01-01,1.00,Checking\n" },
        headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    assert_equal "unsupported_type", JSON.parse(response.body)["error"]
  end

  test "refuses to create an import of an unknown type" do
    assert_no_difference -> { @family.imports.count } do
      post api_v1_imports_url,
        params: { type: "TradesImport", raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test Transaction" },
        headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert_equal "invalid_import_type", response_data["error"]
    assert_equal "type must be one of: #{Import.api_creatable_types.join(', ')}", response_data["message"]
    assert_not_includes response_data["message"], "MonarchImport"
  end

  test "creates a transaction import when no type is given" do
    post api_v1_imports_url,
      params: { raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test Transaction" },
      headers: api_headers(@api_key)

    assert_response :created
    assert_equal "TransactionImport", JSON.parse(response.body)["data"]["type"]
  end

  test "should list imports" do
    get api_v1_imports_url, headers: api_headers(@api_key)
    assert_response :success

    json_response = JSON.parse(response.body)
    assert_not_empty json_response["data"]
    assert_equal @family.imports.count, json_response["meta"]["total_count"]

    import_data = json_response["data"].detect { |data| data["id"] == @import.id }
    assert_not_nil import_data
    assert_equal @import.uploaded?, import_data["status_detail"]["uploaded"]
    assert_equal @import.configured?, import_data["status_detail"]["configured"]
    assert_equal @import.complete? || @import.failed? || @import.revert_failed?, import_data["status_detail"]["terminal"]
  end

  test "lists a cancelled import by status and reports it as terminal" do
    cancelled = @family.imports.create!(
      type: "TransactionImport",
      status: "cancelled",
      raw_file_str: "date,amount,name\n01/01/2024,10.00,Cancelled"
    )

    get api_v1_imports_url(status: "cancelled"), headers: api_headers(@api_key)

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal [ cancelled.id ], json["data"].map { _1["id"] }
    assert_equal "cancelled", json["data"].first["status"]
    assert json["data"].first["status_detail"]["terminal"]
  end

  test "filters imports by status and type" do
    get api_v1_imports_url, params: { status: "complete", type: "PdfImport" }, headers: api_headers(@api_key)

    assert_response :success
    assert_equal [ imports(:pdf_processed).id ], JSON.parse(response.body)["data"].map { |data| data["id"] }
  end

  test "rejects an unknown status or type" do
    {
      status: "done",
      type: "transactionimport"
    }.each do |key, value|
      get api_v1_imports_url, params: { key => value }, headers: api_headers(@api_key)

      assert_response :unprocessable_entity
      body = JSON.parse(response.body)
      assert_equal "validation_failed", body["error"]
      assert_match(/\A#{key} must be one of: /, body["errors"].sole)
    end
  end

  test "rejects an empty status filter" do
    get api_v1_imports_url, params: { status: "" }, headers: api_headers(@api_key)

    assert_response :unprocessable_entity
  end

  test "filters keep imports of statements the member cannot view hidden" do
    member_key = read_only_key_for(users(:family_member))
    private_import = pdf_import_with_row(account: accounts(:investment))
    shared_import = pdf_import_with_row(account: accounts(:depository))

    get api_v1_imports_url, params: { type: "PdfImport", per_page: 100 }, headers: api_headers(member_key)

    assert_response :success
    listed_ids = JSON.parse(response.body)["data"].map { |import| import["id"] }
    assert_includes listed_ids, shared_import.id
    assert_not_includes listed_ids, private_import.id
  end

  test "caps per_page at 100 on imports and their rows" do
    get api_v1_imports_url, params: { per_page: 150 }, headers: api_headers(@api_key)
    assert_equal 100, JSON.parse(response.body)["meta"]["per_page"]

    get rows_api_v1_import_url(@diagnostic_import), params: { per_page: 150 }, headers: api_headers(@api_key)
    assert_equal 100, JSON.parse(response.body)["meta"]["per_page"]
  end

  test "should show import" do
    get api_v1_import_url(@import), headers: api_headers(@api_key)
    assert_response :success

    json_response = JSON.parse(response.body)
    rows = @import.rows.to_a
    valid_rows_count = rows.count(&:valid?)
    invalid_rows_count = rows.length - valid_rows_count

    assert_equal @import.id, json_response["data"]["id"]
    assert_equal @import.status, json_response["data"]["status"]
    assert json_response["data"].key?("status_detail")
    assert_equal @import.uploaded?, json_response["data"]["status_detail"]["uploaded"]
    assert_equal @import.configured?, json_response["data"]["status_detail"]["configured"]
    assert_equal @import.cleaned_from_validation_stats?(invalid_rows_count: invalid_rows_count),
                 json_response["data"]["status_detail"]["cleaned"]
    assert_equal @import.publishable_from_validation_stats?(invalid_rows_count: invalid_rows_count),
                 json_response["data"]["status_detail"]["publishable"]
    assert_equal @import.revertable?, json_response["data"]["status_detail"]["revertable"]
    assert_equal @import.rows_count, json_response["data"]["stats"]["rows_count"]
    assert_equal valid_rows_count, json_response["data"]["stats"]["valid_rows_count"]
    assert_equal invalid_rows_count, json_response["data"]["stats"]["invalid_rows_count"]
    assert_equal @import.mappings.count, json_response["data"]["stats"]["mappings_count"]
    assert_equal @import.mappings.where(mappable_id: nil).count,
                 json_response["data"]["stats"]["unassigned_mappings_count"]
  end

  test "should show Sure import verification" do
    sure_import = @family.imports.create!(type: "SureImport")
    sure_import.ndjson_file.attach(
      io: StringIO.new(build_ndjson([
        { type: "Account", data: {
          id: "account-1",
          name: "API Verified Checking",
          balance: "100.00",
          currency: "USD",
          accountable_type: "Depository"
        } },
        { type: "Valuation", data: {
          id: "valuation-1",
          account_id: "account-1",
          date: "2024-01-14",
          amount: "100.00",
          currency: "USD",
          kind: "opening_anchor"
        } }
      ])),
      filename: "sure.ndjson",
      content_type: "application/x-ndjson"
    )
    sure_import.sync_ndjson_rows_count!
    sure_import.publish

    get api_v1_import_url(sure_import), headers: api_headers(@api_key)

    assert_response :success
    json_response = JSON.parse(response.body)
    verification = json_response.dig("data", "verification")

    assert_equal 1, verification.dig("expected_record_counts", "accounts")
    assert_equal 1, verification.dig("expected_record_counts", "valuations")
    assert_equal "matched", verification.dig("readback", "status")
    assert_equal 1, verification.dig("readback", "actual_delta_counts", "accounts")
    assert_equal 1, verification.dig("readback", "actual_delta_counts", "valuations")
    assert_equal 0, verification.dig("readback", "checked_counts", "balances")
    assert_empty verification.dig("readback", "mismatches")
  end

  test "should list sanitized import row diagnostics" do
    get rows_api_v1_import_url(@diagnostic_import), headers: api_headers(@read_only_api_key)

    assert_response :success
    json_response = JSON.parse(response.body)

    assert_equal 2, json_response["meta"]["total_count"]
    row_data = json_response["data"].find { |row| row["id"] == @diagnostic_row.id }

    assert_not_nil row_data
    assert_equal true, row_data["valid"]
    assert_equal 7, row_data["row_number"]
    assert_equal "Grocery Run", row_data.dig("fields", "name")
    assert_equal @diagnostic_category_name, row_data.dig("fields", "category")
    assert_equal @diagnostic_category.id, row_data.dig("mappings", "category", "mappable", "id")
    assert_equal "Depository", row_data.dig("mappings", "account_type", "value")
    tag_mapping = row_data.dig("mappings", "tags").find { |mapping| mapping["key"] == "Weekly" }
    assert_not_nil tag_mapping
    assert_nil tag_mapping["value"]
    assert_not row_data.key?("raw_file_str")
    refute_includes response.body, @diagnostic_import.raw_file_str
  end

  test "should include validation errors for invalid import rows" do
    get rows_api_v1_import_url(@diagnostic_import), headers: api_headers(@api_key)

    assert_response :success
    json_response = JSON.parse(response.body)
    row_data = json_response["data"].find { |row| row["id"] == @invalid_diagnostic_row.id }

    assert_not_nil row_data
    assert_equal false, row_data["valid"]
    assert_not_empty row_data["errors"]
  end

  test "should paginate import row diagnostics" do
    get rows_api_v1_import_url(@diagnostic_import),
        params: { page: 1, per_page: 1 },
        headers: api_headers(@api_key)

    assert_response :success
    json_response = JSON.parse(response.body)

    assert_equal 1, json_response["data"].length
    assert_equal 2, json_response["meta"]["total_count"]
    assert_equal 1, json_response["meta"]["per_page"]
  end

  test "should list import row diagnostics in source row order" do
    @diagnostic_import.rows.create!(
      source_row_number: 6,
      date: "01/14/2024",
      amount: "-5.00",
      currency: "USD",
      name: "Earlier Source Row"
    )

    get rows_api_v1_import_url(@diagnostic_import), headers: api_headers(@api_key)

    assert_response :success
    json_response = JSON.parse(response.body)

    assert_equal [ 6, 7, 8 ], json_response["data"].map { |row| row["row_number"] }
  end

  test "should not expose another family's import rows" do
    other_family = Family.create!(name: "Other Family", currency: "USD", locale: "en")
    other_import = other_family.imports.create!(type: "TransactionImport", raw_file_str: "date,amount,name")

    get rows_api_v1_import_url(other_import), headers: api_headers(@api_key)

    assert_response :not_found
    json_response = JSON.parse(response.body)
    assert_equal "not_found", json_response["error"]
  end

  test "should not list an import of a statement the member cannot view" do
    member_key = read_only_key_for(users(:family_member))
    private_import = pdf_import_with_row(account: accounts(:investment))
    shared_import = pdf_import_with_row(account: accounts(:depository))

    get api_v1_imports_url, params: { per_page: 100 }, headers: api_headers(member_key)

    assert_response :success
    json_response = JSON.parse(response.body)
    listed_ids = json_response["data"].map { |import| import["id"] }
    assert_not_includes listed_ids, private_import.id
    assert_includes listed_ids, shared_import.id
    assert_includes listed_ids, @diagnostic_import.id
    assert_equal listed_ids.size, json_response["meta"]["total_count"]
  end

  test "should not show an import of a statement the member cannot view" do
    member_key = read_only_key_for(users(:family_member))
    private_import = pdf_import_with_row(account: accounts(:investment))

    get api_v1_import_url(private_import), headers: api_headers(member_key)

    assert_response :not_found
    assert_equal "not_found", JSON.parse(response.body)["error"]

    get api_v1_import_url(private_import), headers: api_headers(@read_only_api_key)
    assert_response :success
  end

  test "should not list rows of an import of a statement the member cannot view" do
    member_key = read_only_key_for(users(:family_member))
    private_import = pdf_import_with_row(account: accounts(:investment))
    shared_import = pdf_import_with_row(account: accounts(:depository))

    get rows_api_v1_import_url(private_import), headers: api_headers(member_key)

    assert_response :not_found
    assert_equal "not_found", JSON.parse(response.body)["error"]

    get rows_api_v1_import_url(shared_import), headers: api_headers(member_key)
    assert_response :success
    assert_equal [ "Statement line" ], JSON.parse(response.body)["data"].map { |row| row.dig("fields", "name") }

    get rows_api_v1_import_url(private_import), headers: api_headers(@read_only_api_key)
    assert_response :success
    assert_equal 1, JSON.parse(response.body)["data"].size
  end

  test "should hide an unlinked statement import from a guest" do
    guest = @family.users.create!(
      first_name: "Guest", last_name: "Viewer", email: "guest-#{SecureRandom.hex(4)}@example.com",
      password: "Password123!", role: "guest", onboarded_at: Time.current
    )
    guest_key = read_only_key_for(guest)
    unlinked_import = pdf_import_with_row(account: nil)

    get api_v1_imports_url, params: { per_page: 100 }, headers: api_headers(guest_key)
    assert_response :success
    assert_not_includes JSON.parse(response.body)["data"].map { |import| import["id"] }, unlinked_import.id

    get rows_api_v1_import_url(unlinked_import), headers: api_headers(guest_key)
    assert_response :not_found
  end

  test "should require authentication for import row diagnostics" do
    get rows_api_v1_import_url(@diagnostic_import)

    assert_response :unauthorized
  end

  test "should require read scope for import row diagnostics" do
    api_key_without_read = ApiKey.new(
      user: @user,
      name: "No Read Key",
      scopes: [],
      source: "web",
      display_key: "no_read_#{SecureRandom.hex(8)}"
    )
    api_key_without_read.save!(validate: false)

    get rows_api_v1_import_url(@diagnostic_import), headers: api_headers(api_key_without_read)

    assert_response :forbidden
  ensure
    api_key_without_read&.destroy
  end

  test "should create import with raw content" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
    json_response = JSON.parse(response.body)
    assert_equal "pending", json_response["data"]["status"]

    created_import = Import.find(json_response["data"]["id"])
    assert_equal csv_content, created_import.raw_file_str
  end

  test "should create import and generate rows when configured" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    assert_difference([ "Import.count", "Import::Row.count" ], 1) do
      post api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
    json_response = JSON.parse(response.body)

    import = Import.find(json_response["data"]["id"])
    assert_equal 1, import.rows_count
    assert_equal "Test Transaction", import.rows.first.name
    assert_equal "-10.00", import.rows.first.amount # Normalized
  end

  test "should create category mappings for configured API import without publishing" do
    category = categories(:food_and_drink)
    csv_content = "date,amount,name,category\n2024-01-01,-10.00,API Grocery,#{category.name}"

    assert_difference("Import::CategoryMapping.count", 1) do
      post api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             category_col_label: "category",
             account_id: @account.id,
             date_format: "%Y-%m-%d",
             publish: "false"
           },
           headers: api_headers(@api_key)
    end

    assert_response :created

    import = Import.find(JSON.parse(response.body)["data"]["id"])
    mapping = import.mappings.categories.find_by!(key: category.name)

    assert_equal "pending", import.status
    assert_equal category, mapping.mappable
  end

  test "should apply category mappings when API import is published automatically" do
    category = categories(:food_and_drink)
    transaction_name = "API Categorized Grocery #{SecureRandom.hex(4)}"
    csv_content = "date,amount,name,category\n2024-01-02,-12.34,#{transaction_name},#{category.name}"

    assert_difference("Transaction.count", 1) do
      perform_enqueued_jobs(only: ImportJob) do
        post api_v1_imports_url,
             params: {
               raw_file_content: csv_content,
               date_col_label: "date",
               amount_col_label: "amount",
               name_col_label: "name",
               category_col_label: "category",
               account_id: @account.id,
               date_format: "%Y-%m-%d",
               publish: "true"
             },
             headers: api_headers(@api_key)
      end
    end

    assert_response :created

    import = Import.find(JSON.parse(response.body)["data"]["id"])
    transaction = import.entries.sole.transaction

    assert_equal "complete", import.status
    assert_equal category, import.mappings.categories.find_by!(key: category.name).mappable
    assert_equal category, transaction.category
  end

  test "should return error response and not auto publish when API import mapping sync fails" do
    TransactionImport.any_instance.stubs(:sync_mappings).raises(StandardError, "mapping failed")
    csv_content = "date,amount,name,category\n2024-01-03,-9.99,API Mapping Failure,Food & Drink"

    assert_difference("Import.count", 1) do
      assert_no_enqueued_jobs only: ImportJob do
        post api_v1_imports_url,
             params: {
               raw_file_content: csv_content,
               date_col_label: "date",
               amount_col_label: "amount",
               name_col_label: "name",
               category_col_label: "category",
               account_id: @account.id,
               date_format: "%Y-%m-%d",
               publish: "true"
             },
             headers: api_headers(@api_key)
      end
    end

    assert_response :internal_server_error
    json_response = JSON.parse(response.body)
    assert_equal "processing_failed", json_response["error"]
    assert_equal "Import was uploaded but could not be processed.", json_response["message"]

    import = Import.find(json_response["import_id"])

    assert_equal "failed", import.status
    assert_equal "Import was uploaded but could not be processed.", import.error
    # Without rows, the web app's "Try again" can't import it uncategorized.
    assert_equal 0, import.rows_count
    assert_empty import.rows
    assert_not import.publishable?
  end

  test "should return error response and not auto publish when API import row generation fails" do
    TransactionImport.any_instance.stubs(:generate_rows_from_csv).raises(StandardError, "row generation failed")
    csv_content = "date,amount,name\n2024-01-04,-9.99,API Row Failure"

    assert_difference("Import.count", 1) do
      assert_no_enqueued_jobs only: ImportJob do
        post api_v1_imports_url,
             params: {
               raw_file_content: csv_content,
               date_col_label: "date",
               amount_col_label: "amount",
               name_col_label: "name",
               account_id: @account.id,
               date_format: "%Y-%m-%d",
               publish: "true"
             },
             headers: api_headers(@api_key)
      end
    end

    assert_response :internal_server_error
    json_response = JSON.parse(response.body)
    assert_equal "processing_failed", json_response["error"]
    assert_equal "Import was uploaded but could not be processed.", json_response["message"]

    import = Import.find(json_response["import_id"])

    assert_equal "failed", import.status
    assert_equal "Import was uploaded but could not be processed.", import.error
    assert_equal 0, import.rows_count
  end

  test "should instantiate RuleImport before generating rows" do
    @family.categories.create!(
      name: "Groceries",
      color: "#407706",
      lucide_icon: "shopping-basket"
    )

    csv_content = <<~CSV
      name,resource_type,active,effective_date,conditions,actions
      "Categorize groceries","transaction",true,2024-01-01,"[{""condition_type"":""transaction_name"",""operator"":""like"",""value"":""grocery""}]","[{""action_type"":""set_transaction_category"",""value"":""Groceries""}]"
    CSV

    assert_difference([ "Import.count", "Import::Row.count" ], 1) do
      post api_v1_imports_url,
           params: {
             type: "RuleImport",
             raw_file_content: csv_content,
             col_sep: ","
           },
           headers: api_headers(@api_key)
    end

    assert_response :created

    json_response = JSON.parse(response.body)
    import = Import.find(json_response["data"]["id"])
    row = import.rows.first

    assert_instance_of RuleImport, import
    assert_equal 1, import.rows_count
    assert_equal "Categorize groceries", row.name
    assert_equal "transaction", row.resource_type
    assert_equal true, row.active
    assert_equal "2024-01-01", row.effective_date
    assert_equal '[{"condition_type":"transaction_name","operator":"like","value":"grocery"}]', row.conditions
    assert_equal '[{"action_type":"set_transaction_category","value":"Groceries"}]', row.actions
  end

  test "should create Sure import with raw NDJSON content" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           },
           headers: api_headers(@api_key)
    end

    assert_response :created

    json_response = JSON.parse(response.body)
    import = Import.find(json_response["data"]["id"])

    assert_instance_of SureImport, import
    assert import.ndjson_file.attached?
    assert_equal 1, import.rows_count
    assert_equal "pending", import.status
  end

  test "should require authentication for Sure import" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           }
    end

    assert_response :unauthorized
  end

  test "should reject Sure import with read-only API key" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :forbidden
    json_response = JSON.parse(response.body)
    assert_equal "insufficient_scope", json_response["error"]
  end

  test "should create Sure import with uploaded NDJSON file" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json
    valid_file = Rack::Test::UploadedFile.new(
      StringIO.new(ndjson_content),
      "application/x-ndjson",
      original_filename: "sure-backup.ndjson"
    )

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             file: valid_file
           },
           headers: api_headers(@api_key)
    end

    assert_response :created

    import = Import.find(JSON.parse(response.body)["data"]["id"])
    assert_instance_of SureImport, import
    assert import.ndjson_file.attached?
    assert_equal 1, import.rows_count
  end

  test "should reject Sure import with no file or raw content" do
    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport"
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "missing_content", json_response["error"]
  end

  test "should reject Sure import uploaded file exceeding max size" do
    test_limit = 1.kilobyte
    large_file = Rack::Test::UploadedFile.new(
      StringIO.new("x" * (test_limit + 1)),
      "application/x-ndjson",
      original_filename: "large.ndjson"
    )

    SureImport.stubs(:max_ndjson_size).returns(test_limit)

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             file: large_file
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "file_too_large", json_response["error"]
  end

  test "should reject Sure import uploaded file with invalid type" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json
    invalid_file = Rack::Test::UploadedFile.new(
      StringIO.new(ndjson_content),
      "application/pdf",
      original_filename: "sure-backup.pdf"
    )

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             file: invalid_file
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "invalid_file_type", json_response["error"]
  end

  test "should clean up Sure import if row sync fails" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json
    SureImport.any_instance.stubs(:sync_ndjson_rows_count!).raises(StandardError, "sync failed")

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           },
           headers: api_headers(@api_key)
    end

    assert_response :internal_server_error
    json_response = JSON.parse(response.body)
    assert_equal "internal_server_error", json_response["error"]
  end

  test "should clean up Sure import if row sync validation fails" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json
    invalid_import = SureImport.new
    invalid_import.errors.add(:base, "invalid rows")
    SureImport.any_instance.stubs(:sync_ndjson_rows_count!).raises(ActiveRecord::RecordInvalid.new(invalid_import))

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "validation_failed", json_response["error"]
    assert_includes json_response["errors"], "invalid rows"
  end

  test "should preserve Sure import if publish queueing fails" do
    ndjson_content = {
      type: "Account",
      data: {
        id: "account_1",
        name: "Checking",
        balance: "100",
        currency: "USD",
        accountable_type: "Depository"
      }
    }.to_json
    ImportJob.stubs(:perform_later).raises(StandardError, "queue offline")

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content,
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :internal_server_error
    json_response = JSON.parse(response.body)
    assert_equal "publish_failed", json_response["error"]

    import = Import.find(json_response["import_id"])
    assert_instance_of SureImport, import
    assert import.ndjson_file.attached?
    assert_equal 1, import.rows_count
    assert_equal "pending", import.status
  end

  test "should preserve Sure import and return preflight errors when auto publish fails preflight" do
    ndjson_content = [
      { type: "Transaction", data: {
        id: "transaction_1",
        account_id: "missing_account",
        date: "2024-01-15",
        amount: "42.50",
        name: "Orphaned transaction",
        currency: "USD"
      } }
    ].map(&:to_json).join("\n")

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content,
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "preflight_failed", json_response["error"]
    assert_includes json_response["errors"].join("\n"), "references missing account_id"

    import = Import.find(json_response["import_id"])
    assert_equal "failed", import.status
    assert import.ndjson_file.attached?
  end

  test "should preserve Sure import and return not publishable when auto publish has no records" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json
    SureImport.any_instance.stubs(:publish_later).raises(
      SureImport::NotPublishableError,
      "raw publishability failure with internal state"
    )

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content,
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "not_publishable", json_response["error"]
    assert_equal "Import was uploaded but has no publishable records.", json_response["message"]
    assert_not json_response.key?("errors")
    refute_includes response.body, "raw publishability failure"

    import = Import.find(json_response["import_id"])
    assert_instance_of SureImport, import
    assert import.ndjson_file.attached?
    assert_equal 1, import.rows_count
    assert_equal "pending", import.status
  end

  test "should return unsupported Sure record errors during auto publish preflight" do
    ndjson_content = [
      { type: "MysteryType", data: { id: "mystery_1" } }
    ].map(&:to_json).join("\n")

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content,
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "preflight_failed", json_response["error"]
    assert_includes json_response["errors"].join("\n"), "unsupported record type MysteryType"

    import = Import.find(json_response["import_id"])
    assert_equal "failed", import.status
  end

  test "should preserve Sure import if auto publish exceeds row count" do
    ndjson_content = { type: "Account", data: { id: "account_1", name: "Checking" } }.to_json
    SureImport.any_instance.stubs(:publish_later).raises(Import::MaxRowCountExceededError)

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content,
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "max_row_count_exceeded", json_response["error"]

    import = Import.find(json_response["import_id"])
    assert_instance_of SureImport, import
    assert import.ndjson_file.attached?
    assert_equal 1, import.rows_count
  end

  test "should reject invalid Sure import NDJSON content" do
    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: "not ndjson"
           },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "invalid_ndjson", json_response["error"]
  end

  test "should preflight CSV import without persisting records" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    assert_no_difference([ "Import.count", "Import::Row.count" ]) do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    json_response = JSON.parse(response.body)
    data = json_response["data"]

    assert_equal "TransactionImport", data["type"]
    assert_equal true, data["valid"]
    assert_equal 1, data["stats"]["rows_count"]
    assert_not data["stats"].key?("valid_rows_count")
    assert_not data["stats"].key?("invalid_rows_count")
    assert_equal %w[date amount name], data["headers"]
    assert_empty data["missing_required_headers"]
    assert_empty data["errors"]
  end

  test "should not preflight against an account the user cannot write" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(
      user: member,
      name: "Member Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_member_rw_#{SecureRandom.hex(8)}"
    )
    Redis.new.del("api_rate_limit:#{member_key.id}")
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"
    preflight = ->(account) do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: account.id
           },
           headers: api_headers(member_key)
    end

    # Not shared with the member: answered like an unknown id.
    preflight.call(accounts(:investment))
    assert_response :not_found

    # Shared read only: visible, but not writable.
    preflight.call(accounts(:credit_card))
    assert_response :forbidden
    assert_equal "forbidden", JSON.parse(response.body)["error"]

    preflight.call(accounts(:depository))
    assert_response :success
  end

  test "should report missing required CSV headers during preflight" do
    csv_content = "name\nMissing Amount"

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal false, data["valid"]
    assert_equal 1, data["stats"]["rows_count"]
    assert_not data["stats"].key?("valid_rows_count")
    assert_not data["stats"].key?("invalid_rows_count")
    assert_equal [ "date", "amount" ], data["missing_required_headers"]
    assert_equal "missing_required_headers", data["errors"].first["code"]
  end

  test "should apply rows_to_skip before CSV preflight header validation" do
    csv_content = [
      "Generated by bank export",
      "posted,amount,description",
      "2024-01-01,-10.00,Coffee"
    ].join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             rows_to_skip: 1,
             date_col_label: "posted",
             amount_col_label: "amount",
             name_col_label: "description",
             account_id: @account.id
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal true, data["valid"]
    assert_equal 1, data["stats"]["rows_count"]
    assert_equal %w[posted amount description], data["headers"]
    assert_empty data["missing_required_headers"]
  end

  test "should preflight semicolon separated CSV content" do
    csv_content = "date;amount;name\n2024-01-01;-10.00;Coffee"

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             col_sep: ";",
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal true, data["valid"]
    assert_equal 1, data["stats"]["rows_count"]
    assert_equal %w[date amount name], data["headers"]
  end

  test "should report invalid preflight CSV parser config without parsing" do
    csv_content = "date,amount,name\n2024-01-01,-10.00,Coffee"

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             col_sep: "",
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal false, data["valid"]
    assert_equal 0, data["stats"]["rows_count"]
    assert_empty data["headers"]
    assert_equal "validation_failed", data["errors"].first["code"]
  end

  test "should reject malformed CSV during preflight" do
    csv_content = "date,amount,name\n2024-01-01,-10.00,\"Coffee Shop"

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "invalid_csv", json_response["error"]
  end

  test "should hide preflight exception message in internal server error response" do
    Import::Preflight.any_instance.stubs(:call).raises(StandardError, "boom with raw internals")

    post preflight_api_v1_imports_url,
         params: {
           raw_file_content: "date,amount,name\n2024-01-01,-10.00,Coffee",
           date_col_label: "date",
           amount_col_label: "amount",
           name_col_label: "name"
         },
         headers: api_headers(@read_only_api_key)

    assert_response :internal_server_error
    json_response = JSON.parse(response.body)
    assert_equal "internal_server_error", json_response["error"]
    assert_equal "Import preflight could not be completed.", json_response["message"]
    refute_includes response.body, "boom with raw internals"
  end

  test "should reject unknown preflight import type" do
    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "FakeImport",
             raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test Transaction"
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert_equal "invalid_import_type", response_data["error"]
    assert_not response_data.key?("errors")
  end

  test "should reject Monarch imports in preflight" do
    post preflight_api_v1_imports_url,
         params: { type: "MonarchImport", raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test Transaction" },
         headers: api_headers(@read_only_api_key)

    assert_response :unprocessable_entity
    assert_equal "invalid_import_type", JSON.parse(response.body)["error"]
  end

  test "should reject import types excluded from preflight" do
    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "QifImport",
             raw_file_content: "!Type:Bank\nD01/01/2024\nT-10.00\nPTest\n^"
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :unprocessable_entity
    response_data = JSON.parse(response.body)
    assert_equal "invalid_import_type", response_data["error"]
    assert_not response_data.key?("errors")
    assert_not_includes response_data["message"], "QifImport"
    assert_not_includes response_data["message"], "PdfImport"
  end

  test "should report empty CSV preflight content as invalid" do
    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: "date,amount,name\n",
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal false, data["valid"]
    assert_equal 0, data["stats"]["rows_count"]
    assert_equal "no_data_rows", data["errors"].first["code"]
    assert_empty data["warnings"]
  end

  test "should preflight Sure import without persisting records" do
    ndjson_content = [
      { type: "Account", data: {
        id: "account_1",
        name: "Checking",
        balance: "100",
        currency: "USD",
        accountable_type: "Depository"
      } }.to_json,
      { type: "Transaction", data: {
        id: "entry_1",
        account_id: "account_1",
        date: "2024-01-01",
        amount: "-5"
      } }.to_json
    ].join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal "SureImport", data["type"]
    assert_equal true, data["valid"]
    assert_equal 2, data["stats"]["rows_count"]
    assert_equal 1, data["stats"]["entity_counts"]["accounts"]
    assert_equal 1, data["stats"]["entity_counts"]["transactions"]
    assert_empty data["errors"]
  end

  test "should reuse an existing Sure import taxonomy match by name instead of blocking preflight (#3113)" do
    @family.tags.create!(name: "Reviewed", color: "#12B76A")
    ndjson_content = [
      { type: "Tag", data: { id: "tag_1", name: "Reviewed" } }
    ].map(&:to_json).join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]
    assert_equal true, data["valid"]
    assert_empty data["errors"]
    assert data["warnings"].any? { |warning| warning.include?("already exists in this family and will be reused") }
  end

  test "should report invalid Sure import accountable type during preflight" do
    ndjson_content = [
      { type: "Account", data: {
        id: "account_1",
        name: "Checking",
        balance: "100",
        currency: "USD",
        accountable_type: "Kernel"
      } }.to_json
    ].join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: ndjson_content
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal false, data["valid"]
    assert_equal "invalid_accountable_type", data["errors"].first["code"]
    assert_includes data["errors"].first["message"], "Kernel"
  end

  test "should report invalid Sure import NDJSON during preflight" do
    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: "not ndjson"
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal false, data["valid"]
    assert_equal 1, data["stats"]["invalid_rows_count"]
    assert_equal "invalid_json", data["errors"].first["code"]
  end

  test "should report non-object Sure import NDJSON records during preflight" do
    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "SureImport",
             raw_file_content: "[]"
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal false, data["valid"]
    assert_equal 1, data["stats"]["invalid_rows_count"]
    assert_equal "invalid_ndjson_record", data["errors"].first["code"]
  end

  test "should report empty Sure import file as invalid during preflight" do
    empty_file = Rack::Test::UploadedFile.new(
      StringIO.new(""),
      "application/x-ndjson",
      original_filename: "empty.ndjson"
    )

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "SureImport",
             file: empty_file
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal false, data["valid"]
    assert_equal 0, data["stats"]["rows_count"]
    assert_equal "no_data_rows", data["errors"].first["code"]
    assert_empty data["warnings"]
  end

  test "should reject preflight with no file or raw content" do
    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: { type: "SureImport" },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    assert_equal "missing_content", JSON.parse(response.body)["error"]
  end

  test "should reject oversized file uploads during preflight" do
    test_limit = 1.kilobyte
    large_file = Rack::Test::UploadedFile.new(
      StringIO.new("x" * (test_limit + 1)),
      "text/csv",
      original_filename: "large.csv"
    )

    Import.stubs(:max_csv_size).returns(test_limit)

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: { file: large_file },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :unprocessable_entity
    assert_equal "file_too_large", JSON.parse(response.body)["error"]
  end

  test "should preflight with read-only API key" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    assert_equal true, JSON.parse(response.body)["data"]["valid"]
  end

  test "should require authentication for preflight" do
    post preflight_api_v1_imports_url, params: {
      raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test Transaction"
    }

    assert_response :unauthorized
  end

  test "should return not found for preflight account outside family" do
    other_family = Family.create!(name: "Other Family", currency: "USD", locale: "en")
    other_depository = Depository.create!(subtype: "checking")
    other_account = Account.create!(
      family: other_family,
      name: "Other Account",
      currency: "USD",
      classification: "asset",
      accountable: other_depository,
      balance: 0
    )

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test Transaction",
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: other_account.id
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :not_found
    assert_equal "record_not_found", JSON.parse(response.body)["error"]
  end

  test "should return not found for malformed preflight account id" do
    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test Transaction",
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: "not-a-uuid"
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :not_found
    assert_equal "record_not_found", JSON.parse(response.body)["error"]
  end

  test "should apply Mint defaults before preflight header validation" do
    mint_content = [
      "Date,Amount,Account Name,Description,Category,Labels,Currency,Notes,Transaction Type",
      "01/01/2024,-8.55,Checking,Starbucks,Food & Drink,Coffee,USD,Morning coffee,debit"
    ].join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "MintImport",
             raw_file_content: mint_content
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal "MintImport", data["type"]
    assert_equal true, data["valid"]
    assert_empty data["missing_required_headers"]
    assert_includes data["required_headers"], "Date"
    assert_includes data["required_headers"], "Amount"
  end

  test "should apply Actual defaults before preflight header validation" do
    actual_content = [
      "Account,Date,Payee,Notes,Category_Group,Category,Amount,Split_Amount,Cleared",
      "Checking Account,2024-01-01,Coffee Shop,Morning coffee,Food,Coffee,-4.25,0,Cleared"
    ].join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "ActualImport",
             raw_file_content: actual_content
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal "ActualImport", data["type"]
    assert_equal true, data["valid"]
    assert_empty data["missing_required_headers"]
    assert_includes data["required_headers"], "Date"
    assert_includes data["required_headers"], "Amount"
  end

  test "should not overwrite explicit Actual preflight column mappings with defaults" do
    actual_content = [
      "Booked On,Value,Payee",
      "2024-01-01,-4.25,Coffee Shop"
    ].join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "ActualImport",
             raw_file_content: actual_content,
             date_col_label: "Booked On",
             amount_col_label: "Value"
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal true, data["valid"]
    assert_equal [ "Booked On", "Value" ], data["required_headers"]
    assert_empty data["missing_required_headers"]
  end

  test "should not overwrite explicit Mint preflight column mappings with defaults" do
    mint_content = [
      "Posted On,Value,Description",
      "01/01/2024,-8.55,Starbucks"
    ].join("\n")

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "MintImport",
             raw_file_content: mint_content,
             date_col_label: "Posted On",
             amount_col_label: "Value"
           },
           headers: api_headers(@read_only_api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]

    assert_equal true, data["valid"]
    assert_equal [ "Posted On", "Value" ], data["required_headers"]
    assert_empty data["missing_required_headers"]
  end

  test "should create import and auto-publish when configured and requested" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    assert_enqueued_with(job: ImportJob) do
      post api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id,
             date_format: "%Y-%m-%d",
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
    json_response = JSON.parse(response.body)
    assert_equal "importing", json_response["data"]["status"]
  end

  test "returns the saved import when auto-publish cannot be enqueued" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"
    ImportJob.stubs(:perform_later).raises(StandardError, "queue offline")

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id,
             date_format: "%Y-%m-%d",
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :internal_server_error
    json_response = JSON.parse(response.body)
    assert_equal "publish_failed", json_response["error"]
    assert_match(/could not be queued/, json_response["message"])

    import = Import.find(json_response["import_id"])
    assert_equal 1, import.rows.count, "the saved rows are still available on retry"
    assert_equal "pending", import.status
  end

  test "publish accepts a JSON boolean and 1 as true" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    [ true, "1", " TRUE " ].each do |publish|
      assert_enqueued_with(job: ImportJob) do
        post api_v1_imports_url,
             params: { raw_file_content: csv_content, date_col_label: "date", amount_col_label: "amount",
                       name_col_label: "name", account_id: @account.id, date_format: "%Y-%m-%d", publish: publish }.to_json,
             headers: api_headers(@api_key).merge("Content-Type" => "application/json")
      end

      assert_response :created, publish.inspect
      assert_equal "importing", JSON.parse(response.body)["data"]["status"]
    end
  end

  test "a JSON null publish flag is absent: the import is created and not published" do
    assert_no_enqueued_jobs(only: ImportJob) do
      post api_v1_imports_url,
           params: { raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test", date_col_label: "date", amount_col_label: "amount",
                     name_col_label: "name", account_id: @account.id, date_format: "%Y-%m-%d", publish: nil }.to_json,
           headers: api_headers(@api_key).merge("Content-Type" => "application/json")
    end

    assert_response :created
    assert_not_equal "importing", JSON.parse(response.body)["data"]["status"]
  end

  test "a publish flag other than true/false/1/0 is a 422 and creates no import" do
    [ "yes", "" ].each do |publish|
      assert_no_difference("Import.count") do
        post api_v1_imports_url,
             params: { raw_file_content: "date,amount,name\n2023-01-01,-10.00,Test", publish: publish },
             headers: api_headers(@api_key)
      end

      assert_response :unprocessable_entity, publish.inspect
      assert_equal "publish must be true or false", JSON.parse(response.body)["message"]
    end
  end

  test "should not create import for account in another family" do
    other_family = Family.create!(name: "Other Family", currency: "USD", locale: "en")
    other_depository = Depository.create!(subtype: "checking")
    other_account = Account.create!(family: other_family, name: "Other Account", currency: "USD", classification: "asset", accountable: other_depository, balance: 0)

    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    post api_v1_imports_url,
          params: {
            raw_file_content: csv_content,
            account_id: other_account.id
          },
          headers: api_headers(@api_key)

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal [ "Account not found" ], json_response["errors"]
  end

  test "should not create import for unknown or malformed account id" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    [ SecureRandom.uuid, "not-a-uuid" ].each do |account_id|
      assert_no_difference("Import.count") do
        post api_v1_imports_url,
             params: { raw_file_content: csv_content, account_id: account_id },
             headers: api_headers(@api_key)
      end

      assert_response :unprocessable_entity
      assert_equal [ "Account not found" ], JSON.parse(response.body)["errors"]
    end
  end

  test "should reject file upload exceeding max size" do
    large_file = Rack::Test::UploadedFile.new(
      StringIO.new("x" * (Import::MAX_CSV_SIZE + 1)),
      "text/csv",
      original_filename: "large.csv"
    )

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: { file: large_file },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "file_too_large", json_response["error"]
  end

  test "should reject file upload with invalid mime type" do
    invalid_file = Rack::Test::UploadedFile.new(
      StringIO.new("not a csv"),
      "application/pdf",
      original_filename: "document.pdf"
    )

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: { file: invalid_file },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "invalid_file_type", json_response["error"]
  end

  test "should reject raw content exceeding max size" do
    # Use a small test limit to avoid Rack request size limits
    test_limit = 1.kilobyte
    large_content = "x" * (test_limit + 1)

    Import.stubs(:max_csv_size).returns(test_limit)

    assert_no_difference("Import.count") do
      post api_v1_imports_url,
           params: { raw_file_content: large_content },
           headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "content_too_large", json_response["error"]
  end

  test "should accept file upload with valid csv mime type" do
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"
    valid_file = Rack::Test::UploadedFile.new(
      StringIO.new(csv_content),
      "text/csv",
      original_filename: "transactions.csv"
    )

    assert_difference("Import.count") do
      post api_v1_imports_url,
           params: {
             file: valid_file,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
  end

  test "should not create import for account the user cannot write" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(
      user: member,
      name: "Member Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_member_rw_#{SecureRandom.hex(8)}"
    )
    Redis.new.del("api_rate_limit:#{member_key.id}")
    csv_content = "date,amount,name\n2023-01-01,-10.00,Test Transaction"

    create_import = ->(account) do
      post api_v1_imports_url,
           params: {
             raw_file_content: csv_content,
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_id: account.id
           },
           headers: api_headers(member_key)
    end

    # Not shared with the member: answered like an unknown id.
    assert_no_difference("Import.count") { create_import.call(accounts(:investment)) }
    assert_response :unprocessable_entity
    assert_equal [ "Account not found" ], JSON.parse(response.body)["errors"]

    # Shared read only: visible, but not writable.
    assert_no_difference("Import.count") { create_import.call(accounts(:credit_card)) }
    assert_response :forbidden
    assert_equal "forbidden", JSON.parse(response.body)["error"]

    assert_difference("Import.count", 1) { create_import.call(accounts(:depository)) }
    assert_response :created
  end

  test "should not publish into a named account the user cannot write" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(
      user: member,
      name: "Member Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_member_rw_#{SecureRandom.hex(8)}"
    )
    Redis.new.del("api_rate_limit:#{member_key.id}")

    # Shared read only: visible, but not writable.
    assert_no_enqueued_jobs(only: ImportJob) { create_import_with_account_column(accounts(:credit_card).name, member_key) }

    assert_response :forbidden
    json_response = JSON.parse(response.body)
    assert_equal "forbidden", json_response["error"]
    assert_equal "pending", Import.find(json_response["import_id"]).status

    assert_enqueued_with(job: ImportJob) { create_import_with_account_column(accounts(:depository).name, member_key) }
    assert_response :created
  end

  test "rows should not identify a matched account the user cannot see" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(
      user: member,
      name: "Member Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_member_rw_#{SecureRandom.hex(8)}"
    )
    Redis.new.del("api_rate_limit:#{member_key.id}")

    # As the web flow stores it: matched against the whole family.
    account_mapping = ->(account, key) do
      create_import_with_account_column(account.name, member_key, publish: "false")
      assert_response :created
      import = Import.find(JSON.parse(response.body).dig("data", "id"))
      import.sync_mappings
      assert_equal account, import.mappings.accounts.sole.mappable

      get rows_api_v1_import_url(import), headers: api_headers(key)
      assert_response :success
      JSON.parse(response.body)["data"].sole.dig("mappings", "account")
    end

    # Not shared with the member.
    hidden = account_mapping.call(accounts(:investment), member_key)
    assert_equal accounts(:investment).name, hidden["key"]
    assert_nil hidden["mappable"]

    # Shared read only: visible, so it is still named.
    shared = account_mapping.call(accounts(:credit_card), member_key)
    assert_equal accounts(:credit_card).id, shared.dig("mappable", "id")

    # The account's owner still sees the match.
    owned = account_mapping.call(accounts(:investment), @api_key)
    assert_equal accounts(:investment).id, owned.dig("mappable", "id")
  end

  test "should answer the same for a hidden account name as for an unknown one" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(
      user: member,
      name: "Member Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_member_rw_#{SecureRandom.hex(8)}"
    )
    Redis.new.del("api_rate_limit:#{member_key.id}")

    answers = [ accounts(:investment).name, "No Such Account" ].map do |account_name|
      assert_no_difference("Account.count") do
        assert_no_enqueued_jobs(only: ImportJob) { create_import_with_account_column(account_name, member_key) }
      end
      assert_response :unprocessable_entity
      publish = JSON.parse(response.body)

      get api_v1_import_url(publish["import_id"]), headers: api_headers(member_key)
      assert_response :success
      shown = JSON.parse(response.body)["data"]

      get rows_api_v1_import_url(publish["import_id"]), headers: api_headers(member_key)
      assert_response :success
      mapping = JSON.parse(response.body)["data"].sole.dig("mappings", "account")

      [ publish.except("import_id"), shown.slice("status_detail", "stats"), mapping.except("key") ]
    end

    assert_equal "not_publishable", answers.first.first["error"]
    assert_equal answers.first, answers.second
  end

  test "should answer the same for a hidden QIF account name as for an unknown one" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(
      user: member,
      name: "Member Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_member_rw_#{SecureRandom.hex(8)}"
    )
    Redis.new.del("api_rate_limit:#{member_key.id}")
    hidden = accounts(:investment)

    answers = [ hidden.name, "No Such Account" ].map do |account_name|
      qif = "!Account\nN#{account_name}\nTBank\n^\n!Type:Bank\nD01/02/2024\nT-10.00\nPTest\n^\n"
      assert_no_difference -> { hidden.entries.count } do
        assert_difference("Account.count", 1) do
          perform_enqueued_jobs(only: ImportJob) do
            post api_v1_imports_url, params: { type: "QifImport", raw_file_content: qif, publish: "true" }, headers: api_headers(member_key)
          end
        end
      end
      data = JSON.parse(response.body)["data"]
      [ response.status, data.slice("status", "status_detail", "stats", "error"), Import.find(data["id"]).status ]
    end

    assert_equal [ 201, "complete" ], answers.first.values_at(0, 2)
    assert_equal answers.first, answers.second
  end

  test "should not publish a QIF file naming two writable accounts" do
    @account.dup.update!(name: @account.name, accountable: @account.accountable_type.constantize.new)
    qif = "!Account\nN#{@account.name}\nTBank\n^\n!Type:Bank\nD01/02/2024\nT-10.00\nPTest\n^\n"

    assert_no_enqueued_jobs(only: ImportJob) do
      post api_v1_imports_url, params: { type: "QifImport", raw_file_content: qif, publish: "true" }, headers: api_headers(@api_key)
    end

    assert_response :unprocessable_entity
    data = JSON.parse(response.body)
    assert_equal "not_publishable", data["error"]
    assert Import.find(data["import_id"]).pending?
  end

  test "should not publish when an account name matches more than one account" do
    @account.dup.update!(name: @account.name)

    assert_no_enqueued_jobs(only: ImportJob) { create_import_with_account_column(@account.name, @api_key) }

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "not_publishable", json_response["error"]
    import = Import.find(json_response["import_id"])
    assert_equal "pending", import.status
    assert_nil import.mappings.accounts.sole.mappable
  end

  test "should use the visible account when a hidden one has the same name" do
    member = users(:family_member)
    member.api_keys.active.destroy_all
    member_key = ApiKey.create!(
      user: member,
      name: "Member Read-Write Key",
      scopes: [ "read_write" ],
      source: "web",
      display_key: "test_member_rw_#{SecureRandom.hex(8)}"
    )
    Redis.new.del("api_rate_limit:#{member_key.id}")
    accounts(:investment).update!(name: accounts(:depository).name)

    assert_enqueued_with(job: ImportJob) { create_import_with_account_column(accounts(:depository).name, member_key) }

    assert_response :created
    import = Import.find(JSON.parse(response.body).dig("data", "id"))
    assert_equal accounts(:depository), import.mappings.accounts.sole.mappable
  end

  test "should keep the import and not publish when rows name no account" do
    assert_no_enqueued_jobs(only: ImportJob) { create_import_with_account_column("", @api_key) }

    assert_response :unprocessable_entity
    json_response = JSON.parse(response.body)
    assert_equal "not_publishable", json_response["error"]
    assert_equal "pending", Import.find(json_response["import_id"]).status
  end

  test "should preflight Mediolanum CSV with preamble and Italian amount headers" do
    csv_content = file_fixture("imports/mediolanum.csv").read

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "MediolanumImport",
             raw_file_content: csv_content,
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]
    assert_equal "MediolanumImport", data["type"]
    assert_equal true, data["valid"], data["errors"].inspect
    assert_empty data["missing_required_headers"]
    assert data["stats"]["rows_count"].positive?
  end

  test "should preflight English Revolut CSV with Amount header aliases" do
    csv_content = file_fixture("imports/revolut_en.csv").read

    assert_no_difference("Import.count") do
      post preflight_api_v1_imports_url,
           params: {
             type: "RevolutImport",
             raw_file_content: csv_content,
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :success
    data = JSON.parse(response.body)["data"]
    assert_equal "RevolutImport", data["type"]
    assert_equal true, data["valid"], data["errors"].inspect
    assert_empty data["missing_required_headers"]
  end

  test "should preserve semicolon separator when creating a Revolut import via API" do
    csv_content = [
      "Type;Product;Completed Date;Description;Amount;Currency;State",
      "Card;Current;2026-08-01;Coffee;-3.50;EUR;COMPLETED"
    ].join("\n")

    assert_difference("Import.count", 1) do
      post api_v1_imports_url,
           params: {
             type: "RevolutImport",
             col_sep: ";",
             raw_file_content: csv_content,
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
    import = Import.order(:created_at).last
    assert_equal "RevolutImport", import.type
    assert_equal ";", import.col_sep
    assert_equal 1, import.rows.count
  end

  test "should preserve explicit comma separator when creating a Revolut import via API" do
    # More semicolons than commas in the header would fool autodetection.
    csv_content = [
      "Completed Date,Description,Amount,Extra;;;;;",
      "2026-08-01,Coffee,-3.50,x;;;;;"
    ].join("\n")

    assert_difference("Import.count", 1) do
      post api_v1_imports_url,
           params: {
             type: "RevolutImport",
             col_sep: ",",
             raw_file_content: csv_content,
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
    import = Import.order(:created_at).last
    assert_equal "RevolutImport", import.type
    assert_equal ",", import.col_sep
    assert_equal 1, import.rows.count
  end

  test "should not auto-publish a Revolut import without a destination account" do
    csv_content = [
      "Type,Product,Completed Date,Description,Amount,Currency,State",
      "Card,Current,2026-08-01,Coffee,-3.50,EUR,COMPLETED"
    ].join("\n")

    assert_no_enqueued_jobs(only: ImportJob) do
      post api_v1_imports_url,
           params: {
             type: "RevolutImport",
             raw_file_content: csv_content,
             publish: "true"
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
    import = Import.order(:created_at).last
    assert_equal 1, import.rows.count
    assert_not_equal "importing", import.status
    assert_not import.publishable?
  end

  test "should not overwrite explicit settings with the Sure-export preset on API create" do
    csv_content = [
      Family::DataExporter::TRANSACTIONS_CSV_HEADERS.join(","),
      "2024-05-15,Checking,42.5,Grocery,,,,USD"
    ].join("\n")

    assert_difference("Import.count", 1) do
      post api_v1_imports_url,
           params: {
             type: "TransactionImport",
             signage_convention: "inflows_positive",
             amount_type_strategy: "signed_amount",
             date_format: "%Y-%m-%d",
             number_format: "1,234.56",
             raw_file_content: csv_content,
             account_id: @account.id
           },
           headers: api_headers(@api_key)
    end

    assert_response :created
    import = Import.order(:created_at).last
    assert_equal "inflows_positive", import.signage_convention
    assert_equal 1, import.rows.count
  end

  private

    def create_import_with_account_column(account_name, api_key, publish: "true")
      post api_v1_imports_url,
           params: {
             raw_file_content: "date,amount,name,account\n2024-01-01,-10.00,Test Transaction,#{account_name}",
             date_col_label: "date",
             amount_col_label: "amount",
             name_col_label: "name",
             account_col_label: "account",
             date_format: "%Y-%m-%d",
             publish: publish
           },
           headers: api_headers(api_key)
    end

    def build_ndjson(records)
      records.map(&:to_json).join("\n")
    end

    def api_headers(api_key)
      { "X-Api-Key" => api_key.plain_key }
    end

    def read_only_key_for(user)
      ApiKey.create!(
        user: user,
        name: "Read-Only Key",
        scopes: [ "read" ],
        source: "web",
        display_key: "test_ro_#{SecureRandom.hex(8)}"
      ).tap { |key| Redis.new.del("api_rate_limit:#{key.id}") }
    end

    def pdf_import_with_row(account:)
      statement = AccountStatement.create_from_upload!(
        family: @family,
        account: account,
        file: uploaded_file(
          filename: "statement-#{SecureRandom.hex(4)}.pdf",
          content_type: "application/pdf",
          content: file_fixture("imports/sample_bank_statement.pdf").binread + SecureRandom.hex(8)
        )
      )
      PdfImport.create_from_statement!(statement: statement).tap do |import|
        import.rows.create!(source_row_number: 1, date: "01-15-2024", amount: "-42.00", currency: "USD", name: "Statement line")
      end
    end
end
