require "test_helper"

class SophtronItemsControllerTest < ActionDispatch::IntegrationTest
  include ActionView::RecordIdentifier

  setup do
    # Exercise controller jobs independently of the daily login sync.
    families(:dylan_family).update!(auto_sync_on_login: false)
    sign_in @user = users(:family_admin)
    @item = @user.family.sophtron_items.create!(
      name: "Sophtron",
      user_id: "developer-user",
      access_key: Base64.strict_encode64("secret-key"),
      customer_id: "cust-1"
    )
  end

  test "select_accounts renders institution connection flow when no institution is connected" do
    SophtronItem.any_instance.stubs(:ensure_customer!).returns("cust-1")

    get select_accounts_sophtron_items_url

    assert_response :success
    assert_includes response.body, "Connect Sophtron Institution"
  end

  test "select_accounts renders institution search after failed connection attempt" do
    @item.update!(user_institution_id: "ui-1", status: :requires_update)
    SophtronItem.any_instance.stubs(:ensure_customer!).returns("cust-1")

    get select_accounts_sophtron_items_url

    assert_response :success
    assert_includes response.body, "Connect Sophtron Institution"
  end

  test "select_accounts renders institution search after stale Sophtron timeout" do
    @item.update!(
      user_institution_id: "ui-1",
      status: :good,
      job_status: "Timeout",
      raw_job_payload: {
        AccountID: "00000000-0000-0000-0000-000000000000",
        JobType: "AddAccounts",
        JobID: "job-1",
        SuccessFlag: false,
        LastStep: "LogInPanel",
        LastStatus: "Timeout"
      }
    )
    SophtronItem.any_instance.stubs(:ensure_customer!).returns("cust-1")

    get select_accounts_sophtron_items_url

    assert_response :success
    assert_includes response.body, "Connect Sophtron Institution"
  end

  test "select_accounts can start a new institution connection when already connected" do
    @item.update!(user_institution_id: "ui-1", status: :good)
    SophtronItem.any_instance.stubs(:ensure_customer!).returns("cust-1")

    get select_accounts_sophtron_items_url(connect_new_institution: true)

    assert_response :success
    assert_includes response.body, "Connect Sophtron Institution"
    assert_includes response.body, 'name="connect_new_institution"'
  end

  test "a connection with no institution links its card to the institution search" do
    get accounts_url

    assert_select "##{dom_id(@item)}" do
      assert_select "a[href='#{select_accounts_sophtron_items_path(return_to: accounts_path)}'][data-turbo-frame=modal]", text: "Connect Sophtron Institution"
      assert_select "a[href='#{setup_accounts_sophtron_item_path(@item)}']", count: 0
    end
  end

  test "a connected institution with no accounts yet links its card to account setup" do
    @item.update!(user_institution_id: "ui-1", status: :good)

    get accounts_url

    assert_select "##{dom_id(@item)}" do
      assert_select "a[href='#{setup_accounts_sophtron_item_path(@item)}']", text: "Set Up New Accounts"
      assert_select "a[href^='#{select_accounts_sophtron_items_path}']", count: 0
    end
  end

  test "an older empty card asks for a new connection, with one lookup for all cards" do
    newer = @user.family.sophtron_items.create!(name: "Newer", user_id: "developer-user", access_key: Base64.strict_encode64("secret-key"), user_institution_id: "ui-1", created_at: 1.minute.from_now)
    Family.any_instance.expects(:configured_sophtron_item).once.returns(newer)

    get accounts_url

    assert_select "##{dom_id(@item)} a[href='#{select_accounts_sophtron_items_path(connect_new_institution: true, return_to: accounts_path)}']"
  end

  test "a card with a login still in progress resumes it instead of starting another" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good)

    get accounts_url

    assert_select "##{dom_id(@item)}" do
      assert_select "a[href='#{connection_status_sophtron_item_path(@item, return_to: accounts_path)}'][data-turbo-frame=modal]", text: "Continue Connecting"
      assert_select "a[href^='#{select_accounts_sophtron_items_path}']", count: 0
    end
  end

  test "connect_institution keeps the job of a login still in progress" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good)
    provider = mock
    provider.expects(:create_user_institution).never
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post connect_institution_sophtron_item_url(@item), params: {
      institution_id: "inst-2",
      institution_name: "Other Bank",
      bank_username: "bank-user",
      bank_password: "bank-pass"
    }

    assert_redirected_to connection_status_sophtron_item_path(@item)
    @item.reload
    assert_equal "job-1", @item.current_job_id
    assert_equal "ui-1", @item.user_institution_id
  end

  test "a login waiting before Sophtron returns its institution is resumed, not replaced" do
    @item.update!(user_institution_id: nil, current_job_id: "job-1", status: :good)
    provider = mock
    provider.expects(:create_user_institution).never
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get accounts_url

    assert_select "##{dom_id(@item)}" do
      assert_select "a[href='#{connection_status_sophtron_item_path(@item, return_to: accounts_path)}']", text: "Continue Connecting"
      assert_select "a[href^='#{select_accounts_sophtron_items_path}']", count: 0
    end

    assert_no_difference "SophtronItem.count" do
      post connect_institution_sophtron_item_url(@item), params: { institution_id: "inst-1", bank_username: "u", bank_password: "p" }
    end

    assert_redirected_to connection_status_sophtron_item_path(@item)
    assert_equal "job-1", @item.reload.current_job_id
  end

  test "a login whose job Sophtron no longer knows can be started again" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good)
    provider = mock
    provider.stubs(:get_job_information).raises(Provider::Sophtron::Error.new("Sophtron resource not found", :not_found))
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)

    refute @item.reload.connection_in_progress?
  end

  test "a verification code still wanted after a timeout keeps the login resumable" do
    job = { JobID: "job-1", SuccessFlag: false, TokenSentFlag: true, LastStep: "TokenInput", LastStatus: "Timeout" }
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good, job_status: "Timeout", raw_job_payload: job)

    assert @item.connection_in_progress?

    @item.update!(raw_job_payload: job.merge(TokenSentFlag: false, LastStep: "LogInPanel"))
    refute @item.connection_in_progress?
  end

  test "a dead login that keeps asking for a code can be replaced after an answer" do
    job = { JobID: "job-1", SuccessFlag: false, TokenSentFlag: true, LastStep: "TokenInput", LastStatus: "Timeout" }
    provider = mock
    provider.stubs(:get_job_information).returns(job)
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    [ -> { provider.stubs(:update_job_token_input).raises(Provider::Sophtron::Error.new("Bad request", :bad_request)) }, -> { provider.stubs(:update_job_token_input).returns({}) } ].each do |answer|
      @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good, job_status: "Timeout", raw_job_payload: job)
      answer.call
      post submit_mfa_sophtron_item_url(@item), params: { mfa_type: "token_input", token_input: "123456" }
      follow_redirect!

      assert_includes response.body, "Verification code"
      refute @item.reload.connection_in_progress?
    end
  end

  test "choosing how to get a code doesn't count as answering it" do
    asked = { JobID: "job-1", SuccessFlag: false, TokenMethod: "[\"SMS\"]", LastStatus: "Timeout" }
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good, raw_job_payload: asked)
    provider = mock
    provider.stubs(:get_job_information).returns(asked.except(:TokenMethod).merge(TokenSentFlag: true))
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    [ true, false ].each do |post_mfa|
      get connection_status_sophtron_item_url(@item, post_mfa: post_mfa)
      assert @item.reload.connection_in_progress?
    end
  end

  test "accounts that can't be loaded after a login leave the connection good" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good)
    provider = mock
    provider.stubs(:get_job_information).returns({ JobID: "job-1", SuccessFlag: true, LastStatus: "Completed" })
    provider.stubs(:get_accounts).raises(Provider::Sophtron::Error.new("Sophtron resource not found", :not_found))
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)

    assert @item.reload.connected_to_institution?
  end

  test "a late answer about a replaced job leaves the new login in progress" do
    gone = Provider::Sophtron::Error.new("Sophtron resource not found", :not_found)
    item_id = @item.id

    [ gone, { SuccessFlag: true }, { SuccessFlag: false, LastStatus: "Timeout" } ].each do |answer|
      @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good, raw_job_payload: nil, job_status: nil)
      provider = Object.new
      provider.define_singleton_method(:get_job_information) do |_job_id|
        SophtronItem.find(item_id).update!(user_institution_id: "ui-2", current_job_id: "job-2")
        answer.is_a?(Hash) ? answer : raise(answer)
      end
      SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

      get connection_status_sophtron_item_url(@item)

      assert @item.reload.connection_in_progress?
      assert_equal %w[job-2 ui-2], [ @item.current_job_id, @item.user_institution_id ]
    end
  end

  test "a late answer about a job another poll finished leaves the open dialog alone" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :good)
    item_id = @item.id
    provider = Object.new
    provider.define_singleton_method(:get_job_information) { |_job_id| SophtronItem.find(item_id).update!(current_job_id: nil) && { SuccessFlag: true } }
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, account_id: accounts(:depository).id)

    assert_response :no_content
  end

  test "connect_institution starts a new login after the last one timed out" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", status: :requires_update)
    provider = mock
    provider.expects(:create_user_institution).returns({ JobID: "job-2", UserInstitutionID: "ui-2" })
    SophtronItem.any_instance.stubs(:ensure_customer!).returns("cust-1")
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post connect_institution_sophtron_item_url(@item), params: {
      institution_id: "inst-1",
      institution_name: "Example Bank",
      bank_username: "bank-user",
      bank_password: "bank-pass"
    }

    assert_redirected_to connection_status_sophtron_item_path(@item)
    assert_equal "job-2", @item.reload.current_job_id
  end

  test "member cannot access Sophtron account selection" do
    sign_in users(:family_member)

    get select_accounts_sophtron_items_url

    assert_redirected_to accounts_path
  end

  test "cannot access another family's Sophtron item" do
    other_item = families(:empty).sophtron_items.create!(
      name: "Other Sophtron",
      user_id: "other-developer-user",
      access_key: Base64.strict_encode64("other-secret")
    )

    get connection_status_sophtron_item_url(other_item)

    assert_response :not_found
  end

  test "connect_institution persists job and user institution ids" do
    provider = mock
    provider.expects(:create_user_institution).with(
      institution_id: "inst-1",
      username: "bank-user",
      password: "bank-pass",
      pin: ""
    ).returns({
      JobID: "job-1",
      UserInstitutionID: "ui-1"
    })

    SophtronItem.any_instance.stubs(:ensure_customer!).returns("cust-1")
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post connect_institution_sophtron_item_url(@item), params: {
      institution_id: "inst-1",
      institution_name: "Example Bank",
      bank_username: "bank-user",
      bank_password: "bank-pass"
    }

    @item.reload
    assert_equal "Sophtron", @item.name
    assert_equal "Example Bank", @item.institution_name
    assert_equal "job-1", @item.current_job_id
    assert_equal "ui-1", @item.user_institution_id
    assert_redirected_to connection_status_sophtron_item_path(@item)
  end

  test "connect_institution creates separate item for additional institution" do
    @item.update!(
      institution_id: "apple-inst",
      institution_name: "Apple / Goldman Sachs",
      user_institution_id: "ui-apple",
      status: :good
    )
    @item.sophtron_accounts.create!(
      name: "Juan",
      account_id: "card-1",
      currency: "USD",
      balance: 1_947.18,
      institution_metadata: {
        name: "Apple / Goldman Sachs",
        user_institution_id: "ui-apple"
      }
    )

    provider = mock
    provider.expects(:create_user_institution).with(
      institution_id: "amazon-inst",
      username: "bank-user",
      password: "bank-pass",
      pin: ""
    ).returns({
      JobID: "job-amazon",
      UserInstitutionID: "ui-amazon"
    })

    SophtronItem.any_instance.stubs(:ensure_customer!).returns("cust-1")
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    assert_difference -> { @user.family.sophtron_items.count }, 1 do
      post connect_institution_sophtron_item_url(@item), params: {
        institution_id: "amazon-inst",
        institution_name: "Amazon",
        bank_username: "bank-user",
        bank_password: "bank-pass",
        connect_new_institution: true
      }
    end

    @item.reload
    new_item = @user.family.sophtron_items.find_by!(user_institution_id: "ui-amazon")

    assert_equal "Apple / Goldman Sachs", @item.institution_name
    assert_equal "ui-apple", @item.user_institution_id
    assert_equal "Amazon", new_item.institution_name
    assert_equal "ui-amazon", new_item.user_institution_id
    assert_equal "job-amazon", new_item.current_job_id
    assert_redirected_to connection_status_sophtron_item_path(new_item, connect_new_institution: "true")
  end

  test "Sophtron bank credentials and mfa inputs are filtered from logs" do
    parameter_filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered_params = parameter_filter.filter(
      bank_username: "bank-user",
      bank_password: "bank-pass",
      security_answers: [ "blue" ],
      captcha_input: "captcha"
    )

    assert_equal "[FILTERED]", filtered_params[:bank_username]
    assert_equal "[FILTERED]", filtered_params[:bank_password]
    assert_equal "[FILTERED]", filtered_params[:security_answers]
    assert_equal "[FILTERED]", filtered_params[:captcha_input]
  end

  # The drawer and connection rows post from the page; a new connection still
  # moves on to accounts rather than re-rendering the panel.
  test "create verifies credentials and persists provisioned customer id" do
    stub_request(:get, "https://api.sophtron.com/api/Institution/HealthCheckAuth")
      .to_return(status: 200, body: "")
    stub_request(:get, "https://api.sophtron.com/api/v2/customers")
      .to_return(status: 200, body: [].to_json)
    stub_request(:post, "https://api.sophtron.com/api/v2/customers")
      .to_return(status: 200, body: {
        CustomerID: "cust-new",
        CustomerName: "Sure family #{@user.family.id}"
      }.to_json)

    assert_difference "SophtronItem.count", 1 do
      post sophtron_items_url, params: {
        sophtron_item: {
          name: "New Sophtron",
          user_id: "developer-user",
          access_key: Base64.strict_encode64("secret-key")
        }
      }, as: :turbo_stream
    end

    item = @user.family.sophtron_items.find_by!(name: "New Sophtron")
    assert_equal "cust-new", item.customer_id
    assert_redirected_to accounts_path
  end

  test "invalid create outside a frame redirects instead of rendering a missing template" do
    assert_no_difference "SophtronItem.count" do
      post sophtron_items_url, params: { sophtron_item: { name: "New Sophtron", user_id: "", access_key: "" } }
    end

    assert_response :see_other
    assert_redirected_to settings_providers_path
    assert_match "can't be blank", flash[:alert]
  end

  test "invalid create from the page shows the error in the panel" do
    post sophtron_items_url,
         params: { sophtron_item: { name: "New Sophtron", user_id: "", access_key: "" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "sophtron-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("can't be blank")
  end

  # The connection row posts from the page. Leaving for Accounts closed the row
  # the save came from.
  test "update from the page re-renders the panel in place instead of leaving for accounts" do
    stub_request(:get, "https://api.sophtron.com/api/Institution/HealthCheckAuth")
      .to_return(status: 200, body: "")

    patch sophtron_item_url(@item),
          params: { sophtron_item: { name: "Renamed Sophtron" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "sophtron-providers-panel"
    assert_includes response.body, %(id="sophtron-providers-panel")
    assert_equal "Renamed Sophtron", @item.reload.name
  end

  test "the re-rendered panel leaves the user ID and access key fields empty instead of echoing them" do
    stub_request(:get, "https://api.sophtron.com/api/Institution/HealthCheckAuth")
      .to_return(status: 200, body: "")

    patch sophtron_item_url(@item), params: { sophtron_item: { name: "Renamed Sophtron" } }, as: :turbo_stream

    %w[user_id access_key].each do |field|
      assert_select "form[action=?] input[name=?]", sophtron_item_path(@item), "sophtron_item[#{field}]" do |inputs|
        assert_nil inputs.first["value"], "#{field} should not be rendered"
      end
    end
    assert_not_includes response.body, "developer-user"
    assert_not_includes response.body, Base64.strict_encode64("secret-key")
  end

  test "update with the user ID and access key left blank keeps both" do
    stub_request(:get, "https://api.sophtron.com/api/Institution/HealthCheckAuth")
      .to_return(status: 200, body: "")

    patch sophtron_item_url(@item),
          params: { sophtron_item: { name: "Renamed Sophtron", user_id: "", access_key: "" } },
          as: :turbo_stream

    @item.reload
    assert_equal "Renamed Sophtron", @item.name
    assert_equal "developer-user", @item.user_id
    assert_equal Base64.strict_encode64("secret-key"), @item.access_key
  end

  test "update with a new user ID and access key replaces the stored ones" do
    stub_request(:get, "https://api.sophtron.com/api/Institution/HealthCheckAuth")
      .to_return(status: 200, body: "")

    patch sophtron_item_url(@item),
          params: { sophtron_item: { user_id: "replacement-user", access_key: Base64.strict_encode64("new-secret-key") } },
          as: :turbo_stream

    @item.reload
    assert_equal "replacement-user", @item.user_id
    assert_equal Base64.strict_encode64("new-secret-key"), @item.access_key
  end

  test "connection_status renders MFA challenge when Sophtron asks for security answers" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      SecurityQuestion: [ "What is your favorite color?" ].to_json,
      SuccessFlag: nil,
      LastStatus: "Waiting"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)

    assert_response :success
    assert_includes response.body, "What is your favorite color?"
  end

  test "connection_status sanitizes captcha image before rendering data uri" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      CaptchaImage: "YWJj+/=\"><svg onload=alert(1)>",
      LastStatus: "Waiting"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)

    assert_response :success
    captcha_src = response.body[/src="data:image\/png;base64,([^"]+)"/, 1]
    assert_equal "YWJj+/=", captcha_src
    assert_no_match(/svg|onload|alert|[<>"\s]/i, captcha_src)
  end

  test "connection_status renders token challenge before failed timeout handling" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1",
      SuccessFlag: false,
      TokenSentFlag: true,
      TokenInputName: "Token",
      LastStep: "TokenInput",
      LastStatus: "Timeout"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)

    assert_response :success
    assert_includes response.body, "Verification code"
    assert_not_includes response.body, "Sophtron could not complete this connection."
  end

  test "connection_status times out after max UI polls" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: SophtronItemsController::CONNECTION_STATUS_MAX_POLLS)

    assert_response :success
    assert_includes response.body, "Sophtron did not finish connecting"
    assert_includes response.body, "Attempt #{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS} of #{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS}"
    assert_equal "requires_update", @item.reload.status
    assert_equal "job-1", @item.current_job_id
  end

  test "connection_status increments polling attempt while job is still running" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: 2)

    assert_response :success
    assert_includes response.body, "Attempt 2 of #{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS}"
    assert_includes response.body, "poll_attempt=3"
    assert_includes response.body, 'data-controller="polling"'
    assert_includes response.body, 'data-polling-frame-id-value="modal"'
    assert_includes response.body, 'data-turbo-prefetch="false"'
    assert_select "a[href*='poll_attempt=3']"
  end

  test "connection_status keeps polling through the third initial attempt for delayed otp" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: 3)

    assert_response :success
    assert_includes response.body, "Attempt 3 of #{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS}"
    assert_includes response.body, "poll_attempt=4"
    assert_not_includes response.body, "Sophtron did not finish connecting"
    assert_not_equal "requires_update", @item.reload.status
  end

  test "connection_status extends polling when Sophtron starts institution login before otp" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1",
      LastStep: "LogInPanel",
      LastStatus: "Started"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: SophtronItemsController::CONNECTION_STATUS_MAX_POLLS)

    assert_response :success
    assert_includes response.body, "Attempt #{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS} of #{SophtronItemsController::LOGIN_PROGRESS_CONNECTION_STATUS_MAX_POLLS}"
    assert_includes response.body, "poll_attempt=#{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS + 1}"
    assert_not_includes response.body, "Sophtron did not finish connecting"
    assert_not_equal "requires_update", @item.reload.status
  end

  test "connection_status keeps polling after initial max when login progress was already seen" do
    @item.update!(
      user_institution_id: "ui-1",
      current_job_id: "job-1",
      raw_job_payload: {
        AccountID: "00000000-0000-0000-0000-000000000000",
        JobType: "AddAccounts",
        JobID: "job-1",
        LastStep: "LogInPanel",
        LastStatus: "Started"
      }
    )
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1",
      LastStep: "LogInPanel",
      LastStatus: "Started"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: SophtronItemsController::CONNECTION_STATUS_MAX_POLLS + 1)

    assert_response :success
    assert_includes response.body, "Attempt #{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS + 1} of #{SophtronItemsController::LOGIN_PROGRESS_CONNECTION_STATUS_MAX_POLLS}"
    assert_includes response.body, "poll_attempt=#{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS + 2}"
    assert_not_includes response.body, "Sophtron did not finish connecting"
    assert_not_equal "requires_update", @item.reload.status
  end

  test "connection_status uses longer polling after mfa is submitted" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1",
      TokenInput: "123456",
      LastStep: "TransactionTable",
      LastStatus: "Started"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: SophtronItemsController::CONNECTION_STATUS_MAX_POLLS, post_mfa: true)

    assert_response :success
    assert_includes response.body, "Attempt #{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS} of 15"
    assert_includes response.body, "poll_attempt=#{SophtronItemsController::CONNECTION_STATUS_MAX_POLLS + 1}"
    assert_not_includes response.body, "Sophtron did not finish connecting"
  end

  test "connection_status renders accounts when post mfa completed job has available accounts" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1",
      TokenInput: "123456",
      LastStep: "TokenInput",
      LastStatus: "Completed"
    })
    provider.expects(:get_accounts).with("ui-1").returns({
      accounts: [
        {
          id: "acct-1",
          account_id: "acct-1",
          account_name: "Sophtron Checking",
          institution_name: "Example Bank",
          balance: "123.45",
          balance_currency: "USD",
          currency: "USD",
          status: "active"
        }.with_indifferent_access
      ],
      total: 1
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: 5, post_mfa: true, accountable_type: "Depository")

    assert_response :success
    assert_includes response.body, "Sophtron Checking"
    assert_not_includes response.body, "poll_attempt=6"

    @item.reload
    assert_nil @item.current_job_id
    assert_equal "good", @item.status
    assert @item.pending_account_setup?
  end

  test "connecting without an account type ends in account setup" do
    accounts = { accounts: [ { id: "acct-1", account_id: "acct-1", account_name: "Visa", balance: "42.00", currency: "USD" }.with_indifferent_access ], total: 1 }

    [ { SuccessFlag: true, LastStatus: "Completed" }, { TokenInput: "123456", LastStep: "TokenInput", LastStatus: "Completed" } ].each do |job|
      @item.update!(user_institution_id: "ui-1", current_job_id: "job-1", raw_job_payload: nil, job_status: nil)
      provider = mock
      provider.expects(:get_job_information).with("job-1").returns(job)
      provider.stubs(:get_accounts).with("ui-1").returns(accounts)
      SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

      # The search and connect forms send the missing type as an empty field.
      get connection_status_sophtron_item_url(@item, accountable_type: "", return_to: accounts_path)

      assert_redirected_to setup_accounts_sophtron_item_path(@item, account_ids: [ "acct-1" ])
      assert_nil @item.reload.current_job_id

      get select_accounts_sophtron_items_url(return_to: accounts_path)
      assert_redirected_to setup_accounts_sophtron_item_path(@item, account_ids: [ "acct-1" ])
    end

    follow_redirect!
    assert_select "select[name^='account_types']", count: 1
  end

  test "account setup lists an account the bank added to a connection that already has one" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    known = @item.sophtron_accounts.create!(account_id: "acct-1", name: "Checking", currency: "USD", balance: 1)
    AccountProvider.create!(account: accounts(:depository), provider: known)
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({ SuccessFlag: true })
    provider.stubs(:get_accounts).with("ui-1").returns({ accounts: [ { id: "acct-2", account_id: "acct-2", account_name: "New Visa", balance: "42.00", currency: "USD" }.with_indifferent_access ], total: 1 })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)
    follow_redirect!

    assert_select "select[name^='account_types']", count: 1
    assert_includes response.body, "New Visa"
  end

  test "account setup after a login offers only the accounts the bank still returns" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    closed = @item.sophtron_accounts.create!(account_id: "acct-old", name: "Old Checking", currency: "USD", balance: 1)
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({ SuccessFlag: true })
    provider.stubs(:get_accounts).with("ui-1").returns({ accounts: [ { id: "acct-2", account_id: "acct-2", account_name: "New Visa", balance: "42.00", currency: "USD" }.with_indifferent_access ], total: 1 })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)
    follow_redirect!

    assert_select "select[name^='account_types']", count: 1
    assert_not_includes response.body, "Old Checking"

    form_ids = css_select("input[name='account_ids[]']").map { |input| input["value"] }
    assert_equal [ "acct-2" ], form_ids
    assert_no_difference "AccountProvider.count" do
      post complete_account_setup_sophtron_item_url(@item), params: { account_types: { closed.id => "Depository" }, account_ids: form_ids }
    end
  end

  test "account setup creates debt accounts with the sign a sync gives them" do
    { "CreditCard" => 42.25, "Loan" => 42.25, "Depository" => -42.25 }.each do |type, balance|
      remote = @item.sophtron_accounts.create!(account_id: type, name: type, currency: "USD", balance: -42.25)
      post complete_account_setup_sophtron_item_url(@item), params: { account_types: { remote.id => type } }

      assert_equal balance, remote.reload.current_account.balance
    end
  end

  test "the search form keeps an account type unset when none was given" do
    get select_accounts_sophtron_items_url(return_to: accounts_path)

    assert_select "input[name=accountable_type]:not([value])"
  end

  test "a failed connection attempt and another tab's login each leave only the other's connection" do
    @item.update!(user_institution_id: "ui-1", status: :good)
    counts_during_calls = []
    provider = Object.new
    provider.define_singleton_method(:create_user_institution) do |institution_id:, **|
      # While a login waits on Sophtron, nothing is saved that another tab could reuse.
      counts_during_calls << SophtronItem.count
      raise Provider::Sophtron::Error.new("down", :api_error) if institution_id == "inst-fail"
      { JobID: "job-2", UserInstitutionID: "ui-2" }
    end
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)
    params = { bank_username: "u", bank_password: "p", connect_new_institution: true }

    [ %w[inst-ok inst-fail], %w[inst-fail inst-ok] ].each do |order|
      SophtronItem.where.not(id: @item.id).destroy_all
      counts_during_calls.clear

      counts_before = order.map do |institution_id|
        SophtronItem.count.tap { post connect_institution_sophtron_item_url(@item), params: params.merge(institution_id: institution_id) }
      end

      assert_equal counts_before, counts_during_calls
      assert_equal [ "ui-2" ], SophtronItem.where.not(id: @item.id).pluck(:user_institution_id)
    end
  end

  test "a new connection from one with an address no longer allowed is saved after the bank login" do
    # Saved before the allow-list existed; the app falls back to the default address for it.
    @item.update_columns(user_institution_id: "ui-1", base_url: "https://sophtron.example.com/api")
    provider = mock
    provider.expects(:create_user_institution).returns({ JobID: "job-2", UserInstitutionID: "ui-2" })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    assert_difference "SophtronItem.count", 1 do
      post connect_institution_sophtron_item_url(@item), params: { institution_id: "inst-2", bank_username: "u", bank_password: "p", connect_new_institution: true }
    end

    new_item = SophtronItem.find_by!(user_institution_id: "ui-2")
    assert_redirected_to connection_status_sophtron_item_path(new_item, connect_new_institution: "true")
    assert_nil new_item.base_url
  end

  test "a failed connection attempt keeps the connection it was started from" do
    provider = mock
    provider.expects(:create_user_institution).raises(Provider::Sophtron::Error.new("down", :api_error))
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    assert_no_difference "SophtronItem.count" do
      post connect_institution_sophtron_item_url(@item), params: { institution_id: "inst-1", bank_username: "u", bank_password: "p" }
    end
  end

  test "polling keeps an account type unset when none was given" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({ LastStatus: "Started" })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, accountable_type: "")

    assert_select "[data-polling-url-value]", count: 1
    assert_select "[data-polling-url-value*='accountable_type=Depository']", count: 0
  end

  test "connecting for an existing account still ends in linking that account" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({ SuccessFlag: true })
    provider.stubs(:get_accounts).returns({ accounts: [ { id: "acct-1", account_id: "acct-1", account_name: "Visa", balance: "42.00", currency: "USD" }.with_indifferent_access ], total: 1 })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, accountable_type: "", account_id: accounts(:depository).id)

    assert_select "form[action='#{link_existing_account_sophtron_items_path}']"
  end

  test "connection_status keeps polling when post mfa completed job has no accounts yet" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1",
      TokenInput: "123456",
      LastStep: "Reset",
      LastStatus: "Completed"
    })
    provider.expects(:get_accounts).with("ui-1").returns({ accounts: [], total: 0 })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item, poll_attempt: 6, post_mfa: true)

    assert_response :success
    assert_includes response.body, "Attempt 6 of #{SophtronItemsController::POST_MFA_CONNECTION_STATUS_MAX_POLLS}"
    assert_includes response.body, "poll_attempt=7"
    assert_not_includes response.body, "Sophtron did not finish connecting"
    assert_equal "job-1", @item.reload.current_job_id
  end

  test "connection_status ignores browser prefetches" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    SophtronItem.any_instance.expects(:sophtron_provider).never

    get connection_status_sophtron_item_url(@item, poll_attempt: 2), headers: { "X-Sec-Purpose" => "prefetch" }

    assert_response :no_content
    assert_nil @item.reload.job_status
  end

  test "connection_status treats Sophtron timeout as failed" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:get_job_information).with("job-1").returns({
      AccountID: "00000000-0000-0000-0000-000000000000",
      JobType: "AddAccounts",
      JobID: "job-1",
      SuccessFlag: false,
      LastStep: "LogInPanel",
      LastStatus: "Timeout"
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    get connection_status_sophtron_item_url(@item)

    assert_response :success
    assert_includes response.body, "Sophtron timed out while the institution was completing login."
    assert_includes response.body, "Unable to connect to the institution"
    assert_includes response.body, "Bank credentials"
    assert_includes response.body, "Verification code"
    assert_select "a[data-turbo-frame=modal]:not([data-turbo=false])", text: "Try connecting again"
    assert_not_includes response.body, "Check Provider Settings"
    @item.reload
    assert_equal "requires_update", @item.status
    assert_nil @item.current_job_id
    assert_nil @item.user_institution_id
  end

  test "submit_mfa sends security answer as array string" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:update_job_security_answer).with("job-1", [ "blue" ]).returns({})

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post submit_mfa_sophtron_item_url(@item), params: {
      mfa_type: "security_answer",
      security_answers: [ "blue" ]
    }

    assert_redirected_to connection_status_sophtron_item_path(@item, post_mfa: true)
  end

  test "submit_mfa rejects too many security answers" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:update_job_security_answer).never

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post submit_mfa_sophtron_item_url(@item), params: {
      mfa_type: "security_answer",
      security_answers: Array.new(SophtronItemsController::MAX_SECURITY_ANSWERS + 1, "blue")
    }

    assert_redirected_to connection_status_sophtron_item_path(@item)
    assert_equal "Security answers are missing or too long.", flash[:alert]
  end

  test "submit_mfa rejects oversized security answers" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:update_job_security_answer).never

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post submit_mfa_sophtron_item_url(@item), params: {
      mfa_type: "security_answer",
      security_answers: [ "a" * (SophtronItemsController::MAX_SECURITY_ANSWER_LENGTH + 1) ]
    }

    assert_redirected_to connection_status_sophtron_item_path(@item)
    assert_equal "Security answers are missing or too long.", flash[:alert]
  end

  test "submit_mfa redirects to post mfa polling window" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    provider = mock
    provider.expects(:update_job_token_input).with("job-1", token_input: "123456").returns({})

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post submit_mfa_sophtron_item_url(@item), params: {
      mfa_type: "token_input",
      token_input: "123456"
    }

    assert_redirected_to connection_status_sophtron_item_path(@item, post_mfa: true)
  end

  test "toggle_manual_sync marks linked Sophtron institution accounts manual" do
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100
    )
    AccountProvider.create!(account: accounts(:depository), provider: sophtron_account)

    assert_not @item.manual_sync?
    assert_not sophtron_account.manual_sync?

    post toggle_manual_sync_sophtron_item_url(@item)

    assert_redirected_to accounts_path
    assert_not @item.reload.manual_sync?
    assert sophtron_account.reload.manual_sync?
    assert_includes SophtronItem.syncable, @item
    assert_equal "Sophtron institution now requires manual sync.", flash[:notice]
  end

  test "toggle_manual_sync can target one Sophtron institution on a mixed item" do
    first_sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Apple Card",
      currency: "USD",
      balance: 100,
      institution_metadata: { name: "Apple", user_institution_id: "ui-apple" }
    )
    second_sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-2",
      name: "Amazon Card",
      currency: "USD",
      balance: 200,
      institution_metadata: { name: "Amazon", user_institution_id: "ui-amazon" }
    )
    AccountProvider.create!(account: accounts(:depository), provider: first_sophtron_account)
    AccountProvider.create!(account: accounts(:credit_card), provider: second_sophtron_account)

    post toggle_manual_sync_sophtron_item_url(@item), params: { user_institution_id: "ui-amazon" }

    assert_not first_sophtron_account.reload.manual_sync?
    assert second_sophtron_account.reload.manual_sync?
  end

  test "toggle_manual_sync makes targeted institution automatic when whole item is manual" do
    first_sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Apple Card",
      currency: "USD",
      balance: 100,
      institution_metadata: { name: "Apple", user_institution_id: "ui-apple" }
    )
    second_sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-2",
      name: "Amazon Card",
      currency: "USD",
      balance: 200,
      institution_metadata: { name: "Amazon", user_institution_id: "ui-amazon" }
    )
    AccountProvider.create!(account: accounts(:depository), provider: first_sophtron_account)
    AccountProvider.create!(account: accounts(:credit_card), provider: second_sophtron_account)
    @item.update!(manual_sync: true)

    post toggle_manual_sync_sophtron_item_url(@item), params: { user_institution_id: "ui-amazon" }

    assert_not @item.reload.manual_sync?
    assert first_sophtron_account.reload.manual_sync?
    assert_not second_sophtron_account.reload.manual_sync?
    assert_equal "Sophtron institution will sync automatically.", flash[:notice]
  end

  test "manual sync starts Sophtron refresh and renders MFA challenge" do
    # Keep the fixture sync on yesterday to cover runs that cross midnight.
    families(:dylan_family).syncs.update_all(created_at: 1.day.ago)
    @item.update!(user_institution_id: "ui-1")
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    AccountProvider.create!(account: accounts(:depository), provider: sophtron_account)

    provider = mock
    provider.expects(:refresh_account).with("acct-1").returns({ JobID: "job-1" })
    provider.expects(:get_job_information).with("job-1").returns({
      SecurityQuestion: [ "What is your favorite color?" ].to_json,
      SuccessFlag: nil,
      LastStatus: "Waiting"
    })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    assert_no_enqueued_jobs only: SyncJob do
      assert_difference -> { @item.syncs.count }, 1 do
        post sync_sophtron_item_url(@item)
      end
    end

    assert_response :success
    assert_includes response.body, "What is your favorite color?"
    assert_equal "job-1", @item.reload.current_job_id
    assert_equal sophtron_account.id, @item.current_job_sophtron_account_id
    assert @item.syncs.ordered.first.syncing?
  end

  test "manual sync creates its own sync when an automatic sync is visible" do
    @item.update!(user_institution_id: "ui-1")
    automatic_sync = @item.syncs.create!
    automatic_sync.start!
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    AccountProvider.create!(account: accounts(:depository), provider: sophtron_account)

    provider = mock
    provider.expects(:refresh_account).with("acct-1").returns({ JobID: "job-1" })
    provider.expects(:get_job_information).with("job-1").returns({
      SecurityQuestion: [ "What is your favorite color?" ].to_json,
      LastStatus: "Waiting"
    })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    assert_difference -> { @item.syncs.count }, 1 do
      post sync_sophtron_item_url(@item)
    end

    assert_response :success
    assert_equal automatic_sync.id, @item.syncs.ordered.second.id
    manual_sync = @item.syncs.ordered.first
    assert_equal [], manual_sync.sync_stats["manual_sync_processed_sophtron_account_ids"]
    assert_includes response.body, "value=\"#{manual_sync.id}\""
    assert_not_includes response.body, "value=\"#{automatic_sync.id}\""
  end

  test "manual sync does not start another refresh while one is active" do
    @item.update!(user_institution_id: "ui-1")
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    AccountProvider.create!(account: accounts(:depository), provider: sophtron_account)
    sync = @item.syncs.create!(sync_stats: { SophtronItemsController::MANUAL_SYNC_PROCESSED_ACCOUNT_IDS_KEY => [] })
    sync.start!
    @item.update!(current_job_id: "job-1", current_job_sophtron_account_id: sophtron_account.id)
    SophtronItem.any_instance.expects(:sophtron_provider).never

    post sync_sophtron_item_url(@item)

    assert_redirected_to connection_status_sophtron_item_path(
      @item,
      manual_sync: true,
      sync_id: sync.id,
      sophtron_account_id: sophtron_account.id
    )
    assert_equal "Sophtron manual sync is already in progress.", flash[:alert]
  end

  test "manual sync refreshes every linked Sophtron account" do
    @item.update!(user_institution_id: "ui-1")
    first_sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    second_sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-2",
      name: "Sophtron Card",
      currency: "USD",
      balance: 200,
      manual_sync: true
    )
    AccountProvider.create!(account: accounts(:depository), provider: first_sophtron_account)
    AccountProvider.create!(account: accounts(:credit_card), provider: second_sophtron_account)

    provider = mock
    sequence = sequence("sophtron manual refresh")
    provider.expects(:refresh_account).with("acct-1").in_sequence(sequence).returns({ JobID: "job-1" })
    provider.expects(:get_job_information).with("job-1").in_sequence(sequence).returns({ LastStatus: "Completed" })
    provider.expects(:refresh_account).with("acct-2").in_sequence(sequence).returns({ JobID: "job-2" })
    provider.expects(:get_job_information).with("job-2").in_sequence(sequence).returns({ LastStatus: "Completed" })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)
    SophtronItem::Importer.any_instance.expects(:import_transactions_after_refresh)
                           .with(first_sophtron_account)
                           .returns({ success: true, transactions_count: 1 })
    SophtronItem::Importer.any_instance.expects(:import_transactions_after_refresh)
                           .with(second_sophtron_account)
                           .returns({ success: true, transactions_count: 1 })
    SophtronAccount::Processor.any_instance.expects(:process).twice.returns({ transactions_imported: 1 })

    assert_enqueued_jobs 2, only: SyncJob do
      post sync_sophtron_item_url(@item)
    end

    assert_response :success
    assert_includes response.body, "Transactions were downloaded after Sophtron verification."
    @item.reload
    assert_nil @item.current_job_id
    assert_nil @item.current_job_sophtron_account_id
    assert_equal(
      [ first_sophtron_account.id, second_sophtron_account.id ].map(&:to_s),
      @item.syncs.ordered.first.sync_stats["manual_sync_processed_sophtron_account_ids"]
    )
    stats = @item.syncs.ordered.first.sync_stats
    assert_equal 2, stats["total_accounts"]
    assert_equal 2, stats["linked_accounts"]
    assert_equal 0, stats["unlinked_accounts"]
    assert_equal 0, stats["total_errors"]
    assert stats.key?("tx_seen")
    assert stats.key?("tx_imported")
    assert stats.key?("tx_updated")
  end

  test "manual sync clears job pointers when refresh job fails" do
    @item.update!(user_institution_id: "ui-1")
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    AccountProvider.create!(account: accounts(:depository), provider: sophtron_account)

    provider = mock
    provider.expects(:refresh_account).with("acct-1").returns({ JobID: "job-1" })
    provider.expects(:get_job_information).with("job-1").returns({
      SuccessFlag: false,
      LastStatus: "Timeout"
    })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post sync_sophtron_item_url(@item)

    assert_redirected_to accounts_path
    @item.reload
    assert_nil @item.current_job_id
    assert_nil @item.current_job_sophtron_account_id
    assert_equal "requires_update", @item.status
    assert_equal "Sophtron manual sync failed", @item.last_connection_error
    assert @item.syncs.ordered.first.failed?
  end

  test "manual sync clears job pointers when job polling raises provider error" do
    @item.update!(user_institution_id: "ui-1")
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    AccountProvider.create!(account: accounts(:depository), provider: sophtron_account)

    provider = mock
    provider.expects(:refresh_account).with("acct-1").returns({ JobID: "job-1" })
    provider.expects(:get_job_information)
            .with("job-1")
            .raises(Provider::Sophtron::Error.new("Sophtron unavailable", :api_error))
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post sync_sophtron_item_url(@item)

    assert_redirected_to accounts_path
    @item.reload
    assert_nil @item.current_job_id
    assert_nil @item.current_job_sophtron_account_id
    assert_equal "requires_update", @item.status
    assert_equal "Sophtron unavailable", @item.last_connection_error
    assert @item.syncs.ordered.first.failed?
  end

  test "manual sync fails and clears job pointers when processing raises" do
    @item.update!(user_institution_id: "ui-1")
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    AccountProvider.create!(account: accounts(:depository), provider: sophtron_account)

    provider = mock
    provider.expects(:refresh_account).with("acct-1").returns({ JobID: "job-1" })
    provider.expects(:get_job_information).with("job-1").returns({ LastStatus: "Completed" })
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)
    SophtronItem::Importer.any_instance.expects(:import_transactions_after_refresh)
                           .with(sophtron_account)
                           .returns({ success: true, transactions_count: 1 })
    SophtronAccount::Processor.any_instance.expects(:process).raises(StandardError.new("processor failed"))

    post sync_sophtron_item_url(@item)

    assert_redirected_to accounts_path
    @item.reload
    assert_nil @item.current_job_id
    assert_nil @item.current_job_sophtron_account_id
    assert_equal "requires_update", @item.status
    assert_equal "processor failed", @item.last_connection_error
    assert @item.syncs.ordered.first.failed?
    assert_equal "Sophtron manual sync failed: Sophtron manual sync could not process the refreshed transactions.", flash[:alert]
    assert_not_includes flash[:alert], "processor failed"
  end

  test "submit_mfa preserves manual sync context" do
    @item.update!(user_institution_id: "ui-1", current_job_id: "job-1")
    sync = @item.syncs.create!
    sophtron_account = @item.sophtron_accounts.create!(
      account_id: "acct-1",
      name: "Sophtron Checking",
      currency: "USD",
      balance: 100,
      manual_sync: true
    )
    provider = mock
    provider.expects(:update_job_token_input).with("job-1", token_input: "123456").returns({})
    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)

    post submit_mfa_sophtron_item_url(@item), params: {
      mfa_type: "token_input",
      token_input: "123456",
      manual_sync: true,
      sync_id: sync.id,
      sophtron_account_id: sophtron_account.id
    }

    assert_redirected_to connection_status_sophtron_item_path(
      @item,
      manual_sync: "true",
      post_mfa: true,
      sophtron_account_id: sophtron_account.id,
      sync_id: sync.id
    )
  end


  test "link_existing_account links manual account to sophtron account" do
    @item.update!(user_institution_id: "ui-1")
    account = accounts(:depository)
    provider = mock
    provider.expects(:get_accounts).with("ui-1").returns({
      accounts: [
        {
          id: "acct-1",
          account_id: "acct-1",
          account_name: "Sophtron Checking",
          balance: "123.45",
          balance_currency: "USD",
          currency: "USD",
          account_type: "checking"
        }.with_indifferent_access
      ],
      total: 1
    })

    SophtronItem.any_instance.stubs(:sophtron_provider).returns(provider)
    SophtronItem.any_instance.stubs(:start_initial_load_later)

    assert_difference "AccountProvider.count", 1 do
      post link_existing_account_sophtron_items_url, params: {
        account_id: account.id,
        sophtron_account_id: "acct-1"
      }
    end

    assert account.reload.linked?
    assert_equal "SophtronAccount", account.account_providers.first.provider_type
    assert_redirected_to accounts_path
  end
end
