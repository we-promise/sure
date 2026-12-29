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

  test "a new bank account starts on checking, and none can still be chosen" do
    get new_depository_url
    assert_select "select[name='account[subtype]'] option[selected]", count: 1, text: "Checking"
    assert_select "select[name='account[subtype]'] option[value='']", text: I18n.t("depositories.form.none")

    assert_difference "Depository.where(subtype: nil).or(Depository.where(subtype: '')).count", 1 do
      post depositories_url, params: { account: { name: "Wallet", balance: 10, currency: "USD", subtype: "", accountable_type: "Depository" } }
    end
  end

  test "a refused bank account keeps the type that was chosen" do
    [ "", "savings" ].each do |subtype|
      post depositories_url, params: { account: { name: "", balance: 10, currency: "USD", subtype: subtype, accountable_type: "Depository" } }

      assert_response :unprocessable_entity
      assert_equal [ subtype ].compact_blank, css_select("select[name='account[subtype]'] option[selected]").map { |option| option["value"] }
    end
  end

  test "editing shows the type the account has, or none" do
    [ nil, "savings" ].each do |subtype|
      @account.accountable.update!(subtype: subtype)
      get edit_depository_url(@account)

      assert_equal [ subtype ].compact, css_select("select[name='account[subtype]'] option[selected]").map { |option| option["value"] }
    end
  end

  # The provider link's visibility and the controller's gate are two
  # expressions of one rule, and they disagreed. ConnectorAuthorizable requires
  # `member_connectable? && Current.user&.member?`; the selector asked only
  # `admin? || member_connectable`, so a GUEST was shown the link and refused
  # on submit -- a control that looks broken rather than one that is absent.
  #
  # One user, one family, one variable: the role changes between the two
  # requests and nothing else does, so a difference can only be the role.
  test "a member-connectable provider is offered to a member and withheld from a guest" do
    config = {
      key: "test_provider",
      name: "Test Provider",
      member_connectable: true,
      new_account_path: ->(_accountable_type, _return_to) { "/test-provider/new" }
    }
    Provider::Factory.stubs(:connection_configs_for_account_type).returns([ config ])

    sign_in user = users(:family_member)

    get new_depository_url(step: "method_select")
    assert_response :success
    assert_select "a[href='/test-provider/new']", { minimum: 1 },
                  "a member may connect this provider and must be offered it"

    user.update!(role: :guest)

    get new_depository_url(step: "method_select")
    assert_response :success
    assert_select "a[href='/test-provider/new']", { count: 0 },
                  "a guest was offered a link require_connector_create! refuses"
  end

  test "the new account form says which day its balance is for" do
    hint = I18n.t("accounts.form.opening_balance_date_hint")

    get new_depository_url
    hint_id = css_select("input[name='account[opening_balance_date]']").sole["aria-describedby"]
    assert_select "##{hint_id}", text: hint

    # Their balance does not follow their transactions.
    [ new_loan_url, new_vehicle_url, new_other_asset_url, new_other_liability_url ].each do |url|
      get url
      assert_select "input[name='account[opening_balance_date]']:not([aria-describedby])"
      assert_select "p", text: hint, count: 0
    end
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

  test "create persists a manually entered iban" do
    post depositories_path, params: {
      account: { name: "IBAN Checking", currency: "USD", balance: 100, accountable_type: "Depository", account_identifier: "de89 3704 0044 0532 0130 00" }
    }

    created = Account.order(:created_at).last
    assert_equal "DE89370400440532013000", created.account_identifier # pipelock:ignore IBAN
  end

  test "create persists an account number with its bank code" do
    post depositories_path, params: {
      account: {
        name: "BSB Checking", currency: "AUD", balance: 100, accountable_type: "Depository",
        account_identifier: "1234 5678", account_identifier_scheme: "BBAN",
        bank_clearing_system: "AUBSB", bank_clearing_member_id: "062-000"
      }
    }

    created = Account.order(:created_at).last
    assert_equal "12345678", created.account_identifier
    assert_equal "BBAN", created.account_identifier_scheme
    assert_equal "AUBSB", created.bank_clearing_system
    assert_equal "062000", created.bank_clearing_member_id
  end

  test "a typed identifier drops the issuer of a provider's scheme" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "778899", account_identifier_scheme: "CUID", account_identifier_issuer: "CHIPS")

    patch depository_path(linked_account), params: {
      account: { account_identifier: "AB1234", account_identifier_scheme: "OTHER",
                 bank_bic: "", bank_clearing_system: "OTHER", bank_clearing_member_id: "" }
    }

    assert_equal [ "AB1234", "OTHER", nil ],
      linked_account.reload.values_at(:account_identifier, :account_identifier_scheme, :account_identifier_issuer)
  end

  test "update with a blank identifier keeps the stored BIC and bank code" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "12345678", account_identifier_scheme: "BBAN",
      bank_clearing_system: "USABA", bank_clearing_member_id: "021000021", bank_bic: "CHASUS33")

    patch depository_path(linked_account), params: {
      account: { name: "Renamed", account_identifier: "", account_identifier_scheme: "IBAN",
                 bank_bic: "", bank_clearing_system: "OTHER", bank_clearing_member_id: "" }
    }

    linked_account.reload
    assert_equal "Renamed", linked_account.name
    assert_equal [ "12345678", "BBAN", nil, "CHASUS33", "USABA", "021000021" ],
      linked_account.slice(*BankAccountIdentifiable::IDENTIFICATION_ATTRIBUTES).values
  end

  # The form saves the account, then saves its attribute locks and touches it
  # in the same transaction; the rematch must still see the first save.
  test "saving an identifier through the account form queues the rematch" do
    assert_enqueued_with(job: RematchCounterpartyAccountsJob, args: [ @account.family ]) do
      patch depository_url(@account), params: {
        account: { name: @account.name, account_identifier_scheme: "IBAN", account_identifier: "DE89370400440532013000" } # pipelock:ignore IBAN
      }
    end
  end

  test "renaming an account through the form queues no rematch" do
    assert_no_enqueued_jobs(only: RematchCounterpartyAccountsJob) do
      patch depository_url(@account), params: { account: { name: "Renamed" } }
    end
  end

  test "a new identifier replaces the whole stored identification" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "12345678", account_identifier_scheme: "BBAN",
      bank_clearing_system: "USABA", bank_clearing_member_id: "021000021", bank_bic: "CHASUS33")

    patch depository_path(linked_account), params: {
      account: { account_identifier: "AT611904300234573201", account_identifier_scheme: "IBAN", bank_bic: "" } # pipelock:ignore IBAN
    }

    linked_account.reload
    assert_equal "AT611904300234573201", linked_account.account_identifier # pipelock:ignore IBAN
    assert_equal "IBAN", linked_account.account_identifier_scheme
    assert_nil linked_account.bank_bic
    assert_nil linked_account.bank_clearing_system
    assert_nil linked_account.bank_clearing_member_id
  end

  test "new account form preselects the family's domestic bank code system" do
    @user.family.update!(country: "AU")

    get new_depository_url

    assert_select "select[name='account[account_identifier_scheme]'] option[selected][value=BBAN]", 1
    assert_select "select[name='account[bank_clearing_system]'] option[selected][value=AUBSB]", 1
    assert_select "input[name='account[bank_clearing_member_id]']", 1
    assert_select "input[name='account[bank_bic]']", 1
  end

  test "new account form preselects IBAN where no domestic bank code system is known" do
    @user.family.update!(country: "DE")

    get new_depository_url

    assert_select "select[name='account[account_identifier_scheme]'] option[selected][value=IBAN]", 1
  end

  test "create does not choke on a stray remove_account_identifier param" do
    assert_difference -> { Account.count } => 1 do
      post depositories_path, params: {
        account: { name: "No Iban Checking", currency: "USD", balance: 100, accountable_type: "Depository", remove_account_identifier: "1" }
      }
    end

    created = Account.order(:created_at).last
    assert_nil created.account_identifier
  end

  test "update persists a manually entered iban through the shared update action" do
    linked_account = accounts(:connected)

    patch depository_path(linked_account), params: {
      account: { account_identifier: "AT611904300234573201" } # pipelock:ignore IBAN
    }

    assert_equal "AT611904300234573201", linked_account.reload.account_identifier # pipelock:ignore IBAN
  end

  test "update with a blank iban field leaves the stored iban unchanged" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch depository_path(linked_account), params: {
      account: { name: "Renamed", account_identifier: "" }
    }

    assert_equal "AT611904300234573201", linked_account.reload.account_identifier # pipelock:ignore IBAN
    assert_equal "Renamed", linked_account.reload.name
  end

  test "update with an iban that normalizes to nothing leaves the stored iban unchanged" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch depository_path(linked_account), params: {
      account: { account_identifier: " - " }
    }

    assert_equal "AT611904300234573201", linked_account.reload.account_identifier # pipelock:ignore IBAN
  end

  test "a failed update still offers to remove the stored iban" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch depository_path(linked_account), params: {
      account: { name: "", remove_account_identifier: "1" }
    }

    assert_response :unprocessable_entity
    assert_select "input[type=checkbox][name='account[remove_account_identifier]']", 1
  end

  test "create re-renders the form with a stray remove_account_identifier when the account must be rebuilt" do
    # A failure whose record is neither the account nor tied to one makes
    # #create rebuild the account from the submitted params.
    Account::OpeningBalanceManager.any_instance.stubs(:set_opening_balance).raises(ActiveRecord::RecordInvalid.new(Depository.new))

    post depositories_path, params: {
      account: { name: "Rebuilt Checking", currency: "USD", balance: 100, accountable_type: "Depository", remove_account_identifier: "1" }
    }

    assert_response :unprocessable_entity
  end

  test "update with remove_account_identifier checked clears the stored iban even with a blank field" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch depository_path(linked_account), params: {
      account: { account_identifier: "", remove_account_identifier: "1" }
    }

    assert_nil linked_account.reload.account_identifier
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

  test "update persists enable_category_matcher through the shared update action" do
    linked_account = accounts(:connected)
    assert linked_account.enable_category_matcher?

    patch depository_path(linked_account), params: {
      account: { enable_category_matcher: "0" }
    }

    refute linked_account.reload.enable_category_matcher?

    patch depository_path(linked_account), params: {
      account: { enable_category_matcher: "1" }
    }

    assert linked_account.reload.enable_category_matcher?
  end

  test "edit form never renders the stored iban" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    get edit_account_url(linked_account)

    assert_response :success
    refute_includes response.body, "AT611904300234573201" # pipelock:ignore IBAN
    assert_select "input[type=checkbox][name='account[remove_account_identifier]'][aria-labelledby='account_remove_account_identifier_label']", 1
    assert_select "#account_remove_account_identifier_label", text: I18n.t("bank_account_identification.fields.remove_label")
  end

  test "iban field is a plain text field that shows only the stored last four" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    get edit_account_url(linked_account)

    assert_response :success
    # Not type=password: password managers would offer to fill the login
    # password into it, and it would then be saved as the IBAN.
    assert_select "input[type=password][name='account[account_identifier]']", 0
    assert_select "input[type=text][name='account[account_identifier]'][autocomplete=off]:not([value])", 1
    assert_select "input[name='account[account_identifier]'][placeholder^=?]", "•••3201"
    refute_includes response.body, "AT611904300234573201" # pipelock:ignore IBAN
  end

  test "iban field placeholder keeps the stored last four after a failed update" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: "AT611904300234573201") # pipelock:ignore IBAN

    patch depository_path(linked_account), params: {
      account: { name: "", account_identifier: "GB82WEST12345698765432" } # pipelock:ignore IBAN
    }

    assert_response :unprocessable_entity
    assert_select "input[name='account[account_identifier]'][placeholder^=?]", "•••3201"
    refute_includes response.body, "GB82WEST12345698765432" # pipelock:ignore IBAN
  end

  test "edit form does not render a remove_account_identifier toggle when no iban is stored" do
    linked_account = accounts(:connected)
    linked_account.update!(account_identifier: nil)

    get edit_account_url(linked_account)

    assert_response :success
    assert_select "input[type=checkbox][name='account[remove_account_identifier]']", 0
  end

  test "edit form renders category matcher toggle only for accounts that support it" do
    get edit_account_url(accounts(:connected))
    assert_response :success
    assert_select "input[type=checkbox][name='account[enable_category_matcher]']", 1

    get edit_account_url(accounts(:depository))
    assert_response :success
    assert_select "input[name='account[enable_category_matcher]']", 0
  end

  # --- member-owned connections (issue #3579) ------------------------------

  test "a member sees only member-connectable providers in the method selector" do
    Provider::Registry.stubs(:plaid_provider_for_region).returns(stub("plaid"))
    Family.any_instance.stubs(:can_connect_plaid_us?).returns(true)
    Family.any_instance.stubs(:can_connect_plaid_eu?).returns(false)

    sign_in users(:family_member)
    get new_depository_path(step: "method_select")

    assert_response :success
    assert_select "a[href=?]", new_plaid_item_path(region: "us", accountable_type: "Depository"), count: 1
    # SimpleFIN is tenant-wide, so it must not be offered to a member even
    # when it is configured.
    assert_select "a[href*=?]", "simplefin", count: 0
  end

  test "an admin still sees every configured provider in the method selector" do
    Provider::Registry.stubs(:plaid_provider_for_region).returns(stub("plaid"))
    Family.any_instance.stubs(:can_connect_plaid_us?).returns(true)
    Family.any_instance.stubs(:can_connect_plaid_eu?).returns(false)

    sign_in users(:family_admin)
    get new_depository_path(step: "method_select")

    assert_response :success
    assert_select "a[href=?]", new_plaid_item_path(region: "us", accountable_type: "Depository"), count: 1
  end

  test "a member is offered manual entry even with no connectable providers" do
    Family.any_instance.stubs(:can_connect_plaid_us?).returns(false)
    Family.any_instance.stubs(:can_connect_plaid_eu?).returns(false)

    sign_in users(:family_member)
    get new_depository_path(step: "method_select")

    assert_response :success
    assert_select "a[href=?]", new_depository_path, count: 1
  end

  test "edit form explains the institution domain and links to Brandfetch settings when the key is missing" do
    Setting.stubs(:brand_fetch_client_id).returns(nil)

    with_self_hosting do
      get edit_account_url(@account)
    end

    assert_response :success
    assert_select "[data-testid=institution-domain-hint]", text: /Brandfetch/
    assert_select "[data-testid=institution-domain-hint] a[href=?]", settings_hosting_path
  end

  test "edit form only explains the institution domain when Brandfetch is configured" do
    Setting.stubs(:brand_fetch_client_id).returns("test-client-id")

    get edit_account_url(@account)

    assert_response :success
    assert_select "[data-testid=institution-domain-hint]", text: I18n.t("accounts.form.institution_domain_hint")
    assert_select "[data-testid=institution-domain-hint] a", 0
  end

  test "update uploads a logo that replaces Brandfetch" do
    @account.update!(logo_selection: "brandfetch")

    patch depository_path(@account), params: {
      account: { logo: fixture_file_upload("square-placeholder.png", "image/png") }
    }

    assert_redirected_to account_path(@account)
    assert @account.reload.logo.attached?
    assert @account.logo_automatic?, "an upload is shown instead of Brandfetch"
  end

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

  test "create with an institution domain fetches an icon for the new account" do
    assert_enqueued_with(job: AccountLogoFetchJob) do
      post depositories_path, params: {
        account: { name: "Krungsri savings", balance: 100, currency: "USD", accountable_type: "Depository",
                   institution_domain: "https://www.krungsri.com/", accountable_attributes: { subtype: "savings" } }
      }
    end

    assert_equal "krungsri.com", Account.order(:created_at).last.read_attribute(:institution_domain)
  end

  test "create applies the icon picked in the new account form instead of fetching one" do
    Account::LogoFetcher.any_instance.expects(:fetch).with(source: "appstore:1").returns(true)

    assert_no_enqueued_jobs only: AccountLogoFetchJob do
      post depositories_path, params: { account: { name: "Krungsri savings", balance: 100, currency: "USD", accountable_type: "Depository",
                   institution_domain: "krungsri.com", accountable_attributes: { subtype: "savings" } }.merge(logo_choice: "appstore:1") }
    end

    assert_redirected_to account_path(Account.order(:created_at).last)
    assert_nil flash[:alert]
  end

  test "create stores an icon uploaded in the new account form" do
    post depositories_path, params: { account: { name: "Krungsri savings", balance: 100, currency: "USD", accountable_type: "Depository",
                   institution_domain: "krungsri.com", accountable_attributes: { subtype: "savings" } }.merge(logo: fixture_file_upload("square-placeholder.png", "image/png")) }

    assert_equal file_fixture("square-placeholder.png").binread, Account.order(:created_at).last.logo.download
  end

  test "create saves nothing when its sync cannot be recorded" do
    create = -> do
      post depositories_path, params: { account: { name: "Krungsri savings", balance: 100, currency: "USD", accountable_type: "Depository",
                     accountable_attributes: { subtype: "savings" } }.merge(logo: fixture_file_upload("square-placeholder.png", "image/png")) }
    end

    Sync.any_instance.stubs(:save!).raises(ActiveRecord::StatementInvalid.new("sync insert failed"))
    assert_no_difference [ "Account.count", "Valuation.count" ] do
      assert_raises(ActiveRecord::StatementInvalid) { create.call }
    end
    Sync.any_instance.unstub(:save!)

    assert_difference [ "Account.count", "Valuation.count" ], 1 do
      create.call
    end
    assert_equal file_fixture("square-placeholder.png").binread, Account.order(:created_at).last.logo.download
  end

  test "new account form offers the picker without an account id" do
    get new_depository_path

    assert_response :success
    assert_select "[data-controller=account-logo-picker] button[form=?]", "logo_options_account"
    assert_select "form#logo_options_account[action=?][data-turbo-frame=?]", logo_options_accounts_path, "logo_field_account"
  end

  test "update with a chosen icon skips the automatic fetch for a new domain" do
    Account::LogoFetcher.any_instance.expects(:fetch).with(source: "yandex").returns(true)

    assert_no_enqueued_jobs only: AccountLogoFetchJob do
      patch depository_path(@account), params: { account: { institution_domain: "krungsri.com", logo_choice: "yandex" } }
    end

    assert_redirected_to account_path(@account)
  end

  test "update without a chosen icon fetches one for a new domain" do
    assert_enqueued_with(job: AccountLogoFetchJob) do
      patch depository_path(@account), params: { account: { institution_domain: "krungsri.com" } }
    end
  end

  test "update saves the account when the chosen icon cannot be downloaded" do
    Account::LogoFetcher.any_instance.expects(:fetch).returns(false)

    patch depository_path(@account), params: { account: { name: "Renamed", logo_choice: "yandex" } }

    assert_redirected_to account_path(@account)
    assert_equal "Renamed", @account.reload.name
    assert_equal I18n.t("accounts.update.logo_not_applied"), flash[:alert]
  end

  test "update falls back to the paced automatic fetch when the chosen icon fails for a new domain" do
    Account::LogoFetcher.any_instance.expects(:fetch).returns(false)
    AccountLogoFetchJob.expects(:perform_paced).once

    patch depository_path(@account), params: { account: { institution_domain: "krungsri.com", logo_choice: "yandex" } }

    assert_redirected_to account_path(@account)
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
