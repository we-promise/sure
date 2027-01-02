require "application_system_test_case"

class AccountStatementUploadsTest < ApplicationSystemTestCase
  setup do
    users(:family_admin).family.update!(auto_sync_on_login: false)
    sign_in users(:family_admin)
    @account = accounts(:depository)
  end

  test "uploading from the vault to a searched account stays on the vault" do
    visit account_statements_path

    choose_account
    attach_statement
    click_on I18n.t("account_statements.form.inbox_upload")

    assert_uploaded
    assert_current_path account_statements_path
    assert_text "Checking_2024-01.csv"
    assert_empty find("input[type=file]").value
    assert_equal @account, AccountStatement.find_by!(filename: "Checking_2024-01.csv").account
  end

  test "Enter picks the searched account without uploading" do
    visit account_statements_path
    attach_statement
    find("#account_id_trigger").click
    search = find_field(I18n.t("helpers.select.search_placeholder"))
    search.set(@account.name)
    search.send_keys(:enter)
    assert_selector "#account_id_trigger", text: @account.name
    assert_not AccountStatement.exists?(filename: "Checking_2024-01.csv")

    click_on I18n.t("account_statements.form.inbox_upload")
    assert_uploaded
    assert_equal @account, AccountStatement.find_by!(filename: "Checking_2024-01.csv").account
  end

  test "uploading from the account page confirms and stays on the statements tab" do
    visit account_path(@account, tab: "statements")

    attach_statement
    click_on I18n.t("account_statements.form.account_upload")

    assert_uploaded
    assert_current_path account_path(@account, tab: "statements")
    assert_text "Checking_2024-01.csv"
    assert_empty find("input[type=file]").value
  end

  test "a statement uploaded without an account can be linked to a searched account" do
    visit account_statements_path
    attach_statement
    click_on I18n.t("account_statements.form.inbox_upload")
    assert_uploaded

    statement = AccountStatement.find_by!(filename: "Checking_2024-01.csv")
    assert_nil statement.account
    statement.update!(suggested_account: nil, match_confidence: nil)
    visit account_statement_path(statement)
    choose_account
    click_on I18n.t("account_statements.show.link_account")

    assert_selector "#notification-tray", text: I18n.t("account_statements.link.success", account: @account.name)
    assert_current_path account_path(@account, tab: "statements")
    assert_equal @account, statement.reload.account
  end

  test "statement row icons show what they do on hover and on keyboard focus" do
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      account: @account,
      file: Rack::Test::UploadedFile.new(StringIO.new("date,amount\n2024-01-01,1\n"), "text/csv", original_filename: "Checking_2024-01.csv")
    )
    visit account_path(@account, tab: "statements")

    within "##{ActionView::RecordIdentifier.dom_id(statement)}" do
      edit = I18n.t("account_statements.table.edit")
      find("a[aria-label='#{edit}'] [data-controller='DS--tooltip']").hover
      assert_selector "[role=tooltip]", text: edit, count: 1

      unlink = I18n.t("account_statements.table.unlink")
      execute_script("document.activeElement.blur(); arguments[0].focus()", find("button[aria-label='#{unlink}']"))
      assert_selector "[role=tooltip]", text: unlink
    end
  end

  private
    def choose_account
      find("#account_id_trigger").click
      fill_in I18n.t("helpers.select.search_placeholder"), with: @account.name.downcase
      assert_no_selector "[role=option]", text: accounts(:credit_card).name
      find("[role=option]", text: @account.name).click
    end

    def attach_statement
      path = Pathname(Dir.mktmpdir).join("Checking_2024-01.csv")
      path.write("date,amount\n2024-01-01,1\n")
      attach_file "account_statement[files][]", path
    end

    def assert_uploaded
      assert_selector "#notification-tray", text: I18n.t("account_statements.create.success", count: 1)
    end
end
