require "test_helper"

class Import::ConfirmsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    ensure_tailwind_build
  end

  test "shows if cleaned" do
    import = imports(:transaction)

    TransactionImport.any_instance.stubs(:cleaned?).returns(true)

    get import_confirm_path(import)
    assert_response :success
  end

  test "a member's account list has only the accounts they can import into" do
    sign_in users(:family_member)
    import = csv_import_naming("New account")

    get import_confirm_path(import, step: 3)

    assert_response :success
    assert_select "option[value='#{accounts(:depository).id}']"
    assert_select "option[value='#{accounts(:credit_card).id}']", count: 0
    assert_select "option[value='#{accounts(:investment).id}']", count: 0
  end

  test "a read only account the file names is still shown as the match" do
    sign_in users(:family_member)
    import = csv_import_naming(accounts(:credit_card).name)

    get import_confirm_path(import, step: 3)

    assert_response :success
    assert_select "option[selected][value='#{accounts(:credit_card).id}']"
  end

  test "a hidden account's name is treated like an unknown one" do
    sign_in users(:family_member)
    import = csv_import_naming(accounts(:investment).name)

    mapping = import.mappings.accounts.sole
    assert_nil mapping.mappable
    assert mapping.create_when_empty

    get import_confirm_path(import, step: 3)

    assert_response :success
    assert_select "option[selected][value='#{Import::Mapping::CREATE_NEW_KEY}']"
  end

  test "a member cleaning a row keeps the hidden account the owner matched" do
    import = csv_import_naming(accounts(:investment).name)
    row = import.rows.first
    sign_in users(:family_member)

    patch import_row_path(import, row), params: { import_row: { name: "Cleaned" } }

    assert_equal "Cleaned", row.reload.name
    assert_equal accounts(:investment), import.mappings.accounts.sole.reload.mappable
  end

  test "cleaning a row keeps the match when the member has an account with the same name" do
    import = csv_import_naming(accounts(:investment).name)
    accounts(:depository).update!(name: accounts(:investment).name)
    sign_in users(:family_member)

    patch import_row_path(import, import.rows.first), params: { import_row: { name: "Cleaned" } }

    assert_equal accounts(:investment), import.mappings.accounts.sole.reload.mappable
  end

  test "cleaning a row keeps an account chosen for a different name" do
    import = csv_import_naming("Name in the file")
    mapping = import.mappings.accounts.sole
    patch import_mapping_path(import, mapping), params: { import_mapping: { mappable_id: accounts(:depository).id, key: mapping.key } }

    patch import_row_path(import, import.rows.first), params: { import_row: { name: "Cleaned" } }

    assert_equal accounts(:depository), mapping.reload.mappable
    assert_not mapping.create_when_empty
  end

  test "an account's owner still gets it matched and listed" do
    import = csv_import_naming(accounts(:investment).name)

    assert_equal accounts(:investment), import.mappings.accounts.sole.mappable

    get import_confirm_path(import, step: 3)

    assert_response :success
    assert_select "option[selected][value='#{accounts(:investment).id}']"
  end

  test "localizes mapping step labels in German" do
    import = imports(:transaction)
    @user.update!(locale: "de")
    TransactionImport.any_instance.stubs(:cleaned?).returns(true)

    get import_confirm_path(import)

    assert_response :success
    assert_select "span.sr-only", text: "Schritt 1", count: 1
    assert_select "span.sr-only", text: "Schritt 2", count: 1
    assert_select "span.sr-only", text: "Schritt 3", count: 1
  end

  test "preserves mapping step labels in English" do
    import = imports(:transaction)
    @user.update!(locale: "en")
    TransactionImport.any_instance.stubs(:cleaned?).returns(true)

    get import_confirm_path(import)

    assert_response :success
    assert_select "span.sr-only", text: "Step 1", count: 1
    assert_select "span.sr-only", text: "Step 2", count: 1
    assert_select "span.sr-only", text: "Step 3", count: 1
  end

  test "redirects if not cleaned" do
    import = imports(:transaction)

    TransactionImport.any_instance.stubs(:cleaned?).returns(false)

    get import_confirm_path(import)
    assert_redirected_to import_clean_path(import)
    assert_equal "You have invalid data, please edit until all errors are resolved", flash[:alert]
  end

  private

    # Through the configuration step, which matches the names in the file.
    def csv_import_naming(account_name)
      import = families(:dylan_family).imports.create!(type: "TransactionImport", raw_file_str: "date,amount,name,account\n2024-01-01,-10.00,Test,#{account_name}")
      patch import_configuration_path(import), params: { import: {
        date_col_label: "date", amount_col_label: "amount", name_col_label: "name", account_col_label: "account", date_format: "%Y-%m-%d"
      } }
      assert_redirected_to import_clean_path(import)
      import.reload
    end
end
