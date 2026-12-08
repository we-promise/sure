require "test_helper"

class DepositoriesControllerTest < ActionDispatch::IntegrationTest
  include AccountableResourceInterfaceTest
  include ActionView::RecordIdentifier

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
  end

  # The select sits on the account form, not inside `fields_for :accountable`,
  # so `label: true` would read Account's attribute name. The form passes the
  # Depository one instead.
  test "the account type select is labelled from the locale" do
    get new_depository_url
    assert_response :success
    assert_select "label[for=account_subtype]", text: "Account type"
  end

  test "create falls back to the stored return_to when no form param is present" do
    get new_account_path(return_to: transactions_path) # StoreLocation captures it into the session

    assert_difference -> { Account.count } => 1 do
      post depositories_path, params: {
        account: { name: "Return To Checking", currency: "USD", balance: 100, accountable_type: "Depository" }
      }
    end

    assert_redirected_to transactions_path
  end

  test "create prefers the form return_to over the session value" do
    get new_account_path(return_to: transactions_path) # session return_to

    post depositories_path, params: {
      account: { name: "Form RT Checking", currency: "USD", balance: 100, accountable_type: "Depository", return_to: budgets_path }
    }

    assert_redirected_to budgets_path
  end

  test "create ignores an external return_to (open-redirect guard)" do
    post depositories_path, params: {
      account: { name: "Evil RT Checking", currency: "USD", balance: 100, accountable_type: "Depository", return_to: "https://evil.example/phish" }
    }

    created = Account.order(:created_at).last
    assert_redirected_to account_path(created) # not the external URL
  end

  test "an edit saved through Turbo returns to the page it was opened on with a refresh" do
    patch depository_path(@account),
      params: { account: { name: "Renamed", accountable_type: "Depository" } },
      headers: { "Accept" => "text/vnd.turbo-stream.html", "Referer" => account_url(@account, tab: "activity") },
      as: :turbo_stream

    assert_response :success
    assert_equal "Renamed", @account.reload.name
    assert_match %(<turbo-stream action="redirect" target="#{account_url(@account, tab: "activity")}">), response.body
    assert_equal I18n.t("accounts.update.success", type: "Depository"), flash[:notice]
  end

  test "an edit saved through Turbo ignores a referer from another host" do
    patch depository_path(@account),
      params: { account: { name: "Renamed", accountable_type: "Depository" } },
      headers: { "Accept" => "text/vnd.turbo-stream.html", "Referer" => "https://evil.example/phish" },
      as: :turbo_stream

    assert_match %(target="#{account_path(@account)}"), response.body
  end

  test "an edit that fails through Turbo re-renders the form" do
    patch depository_path(@account),
      params: { account: { name: "", accountable_type: "Depository" } },
      headers: { "Accept" => "text/vnd.turbo-stream.html, text/html" }

    assert_response :unprocessable_entity
    assert_select "form[action='#{depository_path(@account)}']:not([data-turbo='false'])"
    assert_not_equal "", @account.reload.name
  end

  test "the edit form submits through Turbo; the new-account form posts the page" do
    get edit_depository_path(@account)
    assert_select "form[action='#{depository_path(@account)}']:not([data-turbo='false'])"

    get new_depository_path
    assert_select "form[data-turbo='false']"
  end

  # --- member-owned connections (issue #3579) ------------------------------

  # The form posts a blank subtype, which saves the depository too. Locking
  # that change touches the account; the upload must still reach storage.
  test "update stores an uploaded logo when the same submit changes the accountable" do
    assert_nil @account.accountable.subtype

    patch depository_path(@account), params: {
      account: { subtype: "", logo: fixture_file_upload("square-placeholder.png", "image/png") }
    }

    assert_redirected_to account_path(@account)
    assert_equal file_fixture("square-placeholder.png").binread, @account.reload.logo.download
  end

  test "update rejects a logo that is not an image" do
    patch depository_path(@account), params: {
      account: { logo: fixture_file_upload("test.txt", "text/plain") }
    }

    assert_response :unprocessable_entity
    assert_not @account.reload.logo.attached?
  end

  test "update applies the icon chosen in the form" do
    Account::LogoFetcher.any_instance.expects(:fetch).with(source: "appstore:123").returns(true)

    patch depository_path(@account), params: { account: { name: "Renamed", logo_choice: "appstore:123" } }

    assert_redirected_to account_path(@account)
    assert_equal "Renamed", @account.reload.name
    assert_nil flash[:alert]
  end

  test "create attaches an icon uploaded in the new account form" do
    post depositories_path, params: { account: { name: "Krungsri savings", balance: 100, currency: "USD", accountable_type: "Depository",
                   institution_domain: "krungsri.com", accountable_attributes: { subtype: "savings" } }.merge(logo: fixture_file_upload("square-placeholder.png", "image/png")) }

    assert Account.order(:created_at).last.logo.attached?
  end

  test "new account form offers the picker without an account id" do
    get new_depository_path

    assert_response :success
    assert_select "[data-controller=account-logo-picker] button[form=?]", "logo_options_account"
    assert_select "form#logo_options_account[action=?][data-turbo-frame=?]", logo_options_accounts_path, "logo_field_account"
  end

  test "update saves the account when the chosen icon cannot be downloaded" do
    Account::LogoFetcher.any_instance.expects(:fetch).returns(false)

    patch depository_path(@account), params: { account: { name: "Renamed", logo_choice: "yandex" } }

    assert_redirected_to account_path(@account)
    assert_equal "Renamed", @account.reload.name
    assert_equal I18n.t("accounts.update.logo_not_applied"), flash[:alert]
  end

  test "update lets an upload win over an icon chosen in the same form" do
    Account::LogoFetcher.any_instance.expects(:fetch).never

    patch depository_path(@account), params: {
      account: { logo: fixture_file_upload("square-placeholder.png", "image/png"), logo_choice: "yandex" }
    }

    assert_redirected_to account_path(@account)
    assert @account.reload.logo.attached?
  end

  test "update leaves the icon alone when the form fails" do
    @account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "mine.png")

    patch depository_path(@account), params: { account: { name: "", logo_choice: "remove" } }

    assert_response :unprocessable_entity
    assert @account.reload.logo.attached?
  end

  test "edit form previews the icon and keeps the choice for saving" do
    @account.update!(institution_domain: "tbank.ru")
    @account.logo.attach(io: file_fixture("square-placeholder.png").open, filename: "mine.png")

    get edit_account_url(@account)

    assert_response :success
    frame = dom_id(@account, :logo_field)
    assert_select "[data-controller=account-logo-picker]" do
      assert_select "turbo-frame##{frame}" do
        assert_select "button[form=?][data-action='account-logo-picker#search'][data-turbo=true]", dom_id(@account, :logo_options)
        assert_select "button[type=button][data-action='account-logo-picker#remove']"
        assert_select "template[data-account-logo-picker-target=fallback]"
      end
      assert_select "input[type=hidden][name='account[logo_choice]'][data-account-logo-picker-target=choice]"
      assert_select "input[type=file][name='account[logo]'][data-account-logo-picker-target=file]"
    end
    assert_select "form[id=?][action=?][method=get][data-turbo-frame=?]", dom_id(@account, :logo_options), logo_options_account_path(@account), frame do
      assert_select "input[type=hidden][name=institution_domain][value=?]", "tbank.ru"
      assert_select "input[type=hidden][name=institution_name]"
    end
  end

  test "edit form offers the picker before a domain is saved" do
    @account.update!(institution_domain: nil)

    get edit_account_url(@account)

    assert_select "button[form=?]", dom_id(@account, :logo_options)
  end
end
