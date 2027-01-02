# Shared authorization tests for a provider's select_existing_account and
# link_existing_account actions. The including test must sign in
# users(:family_admin); the linked-to accounts belong to users(:family_member).
#
#   include ProviderLinkAuthorizationTests
#   provider_link_authorization_tests(
#     select_url: :select_existing_account_foo_items_url,
#     link_url: :link_existing_account_foo_items_url,
#     target: ->(owner) { account this provider may link to, owned by owner },
#     provider_account: -> { a new, unlinked provider account },
#     provider_param: :foo_account_id,
#     params: -> { { foo_item_id: @foo_item.id } },   # optional
#     prepare: -> { stub provider API calls },        # optional, runs before each request
#     select_renders: true,                           # optional: writable select renders 200
#     relinks: false,                                 # link moves an existing link
#     dialog_names_linked: false,                     # select lists linked accounts by name
#     setup_url: ->(provider_record) { url },         # optional: setup form offering existing accounts
#     refused_as_missing: "foo_items",                # optional: see below
#     unshared_as_missing: false                      # optional: see below
#   )
#
# A provider served by ProviderItemsController looks the account up among those
# the user can write, so an unwritable one is refused as missing: a redirect
# with "<refused_as_missing>.<action>.no_account_specified" rather than
# accounts.not_authorized, whatever the format. A missing account_id gets the
# same answer, so each of those refusals is paired with the same request for a
# writable account, which must go through.
#
# A provider that looks the account up among those the user can access answers
# an account it was never shared at all exactly as it answers an unknown id, so
# the response does not reveal that the account exists. unshared_as_missing
# makes the no-share refusals compare the two responses; a visible account the
# user cannot write still gets the explicit refusal.
#
# ProviderLinkAuthorizationCoverageTest fails for any link route whose
# controller test does not call this.
module ProviderLinkAuthorizationTests
  extend ActiveSupport::Concern

  REFUSED_SHARES = { "no share" => nil, "read_only" => "read_only", "read_write" => "read_write" }.freeze

  included do
    include ActiveJob::TestHelper
    include SqlQueryCapture
  end

  class_methods do
    def provider_link_authorization_tests(select_url:, link_url:, target:, provider_account:, provider_param:,
                                          params: -> { {} }, prepare: -> { }, select_renders: true,
                                          relinks: false, dialog_names_linked: false, setup_url: nil,
                                          refused_as_missing: nil, unshared_as_missing: false)
      config = { select_url:, link_url:, target:, provider_account:, provider_param:, params:, prepare:,
                 refused_as_missing: }
      define_method(:provider_link_config) { config }

      REFUSED_SHARES.each do |label, permission|
        test "select_existing_account refuses an admin with #{label} on the account" do
          account = provider_link_member_account(permission)

          if permission.nil? && unshared_as_missing
            assert_provider_link_answered_as_missing(account) do |account_id|
              get provider_link_url(:select_url), params: provider_link_params.merge(account_id: account_id)
            end
          else
            get provider_link_url(:select_url), params: provider_link_params.merge(account_id: account.id)

            assert_provider_link_refused(:select_existing_account)
          end
          assert_provider_link_writable_accepted(:select_existing_account) if refused_as_missing
        end

        test "link_existing_account refuses an admin with #{label} on the account" do
          account = provider_link_member_account(permission)
          provider_record = provider_link_new_provider_account

          assert_no_difference [ "AccountProvider.count", "Sync.count" ] do
            if permission.nil? && unshared_as_missing
              assert_provider_link_answered_as_missing(account) do |account_id|
                post provider_link_url(:link_url), params: provider_link_link_params(account, provider_record).merge(account_id: account_id)
              end
            else
              post provider_link_url(:link_url), params: provider_link_link_params(account, provider_record)

              assert_provider_link_refused(:link_existing_account)
            end
          end

          assert_nil provider_record.reload.account_provider
          assert_provider_link_writable_accepted(:link_existing_account) if refused_as_missing
        end
      end

      # The dialog opens in the "modal" Turbo frame, which follows a redirect
      # inside itself: the page behind stays put and the alert is lost. A
      # provider refusing as missing still answers with that redirect.
      unless refused_as_missing
        test "select_existing_account refused inside a turbo frame leaves the frame for Accounts" do
          account = provider_link_member_account("read_write")

          get provider_link_url(:select_url), params: provider_link_params.merge(account_id: account.id),
              headers: { "Turbo-Frame" => "modal" }

          assert_response :success
          assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", accounts_path
          assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
        end
      end

      json_refusal = refused_as_missing ? "a redirect" : "403"
      test "link_existing_account answers json with #{json_refusal} for an account the admin cannot write" do
        account = provider_link_member_account("read_write")
        provider_record = provider_link_new_provider_account

        assert_no_difference "AccountProvider.count" do
          post provider_link_url(:link_url), params: provider_link_link_params(account, provider_record), as: :json
        end

        if refused_as_missing
          assert_provider_link_refused(:link_existing_account)
          assert_provider_link_writable_accepted(:link_existing_account, as: :json)
        else
          assert_response :forbidden
          assert_equal I18n.t("accounts.not_authorized"), response.parsed_body["error"]
        end
      end

      # The modal's form submits as turbo_stream. With no Referer the refusal
      # must still redirect somewhere, or the dialog is left open: a
      # turbo-stream redirect to Accounts, or for a provider refusing as
      # missing, an HTTP redirect there.
      turbo_refusal = refused_as_missing ? "with a redirect" : "with a redirect stream"
      test "link_existing_account refuses a turbo_stream request without a referer #{turbo_refusal}" do
        account = provider_link_member_account("read_write")
        provider_record = provider_link_new_provider_account

        assert_no_difference "AccountProvider.count" do
          post provider_link_url(:link_url), params: provider_link_link_params(account, provider_record),
               headers: { "Accept" => "text/vnd.turbo-stream.html" }
        end

        if refused_as_missing
          assert_provider_link_refused(:link_existing_account)
          assert_provider_link_writable_accepted(:link_existing_account, headers: { "Accept" => "text/vnd.turbo-stream.html" })
        else
          assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
          assert_includes response.body, %(<turbo-stream action="redirect" target="#{accounts_path}">)
        end
      end

      test "an admin with full_control on the account can select and link it" do
        account = provider_link_member_account("full_control")
        provider_record = provider_link_new_provider_account

        get provider_link_url(:select_url), params: provider_link_params.merge(account_id: account.id)
        if select_renders
          assert_response :success
        else
          refute_equal I18n.t("accounts.not_authorized"), flash[:alert]
        end

        assert_difference "AccountProvider.count", 1 do
          post provider_link_url(:link_url), params: provider_link_link_params(account, provider_record)
        end
        assert_equal account, provider_record.reload.account_provider.account
      end

      # The setup form's "link to an existing account" dropdown submits to
      # link_existing_account, so it offers only accounts that action accepts.
      if setup_url
        test "setup_accounts offers only accounts the admin can write as link targets" do
          provider_record = provider_link_new_provider_account
          refused = REFUSED_SHARES.values.map { |permission| provider_link_member_account(permission) }
          writable = [ provider_link_member_account("full_control"), provider_link_admin_account ]

          instance_exec(&provider_link_config[:prepare])
          get instance_exec(provider_record, &setup_url)

          # One dropdown per unlinked provider account, so a writable account
          # may appear in several; a refused one must appear in none.
          assert_response :success
          writable.each { |account| assert_select %(option[value="#{account.id}"]), minimum: 1 }
          refused.each { |account| assert_select %(option[value="#{account.id}"]), count: 0 }
        end
      end

      return unless relinks

      REFUSED_SHARES.each do |label, permission|
        test "link_existing_account refuses to move a link off an account the admin holds #{label} on" do
          holder = provider_link_member_account(permission)
          provider_record = provider_link_new_provider_account
          AccountProvider.create!(account: holder, provider: provider_record)
          target_account = provider_link_admin_account

          assert_no_enqueued_jobs(only: DestroyJob) do
            assert_no_difference "AccountProvider.count" do
              post provider_link_url(:link_url), params: provider_link_link_params(target_account, provider_record)
            end
          end

          assert_provider_link_refused(:link_existing_account)
          assert_equal holder, provider_record.reload.account_provider.account
          refute holder.reload.pending_deletion?
        end
      end

      # The pre-lock check answers about the mapping as it was when it looked.
      # A second request can move the link between that read and the lock, and
      # the mutation then runs against a holder nobody authorized -- one that
      # several providers go on to queue for deletion. Here the early check
      # reads a holder the user can write, loading it onto the controller's
      # record as the real check does, and the link then moves to one they
      # cannot: that interleaving without threads. The check under the lock
      # must read the holder afresh, not the one loaded before it.
      test "link_existing_account refuses a relink when the holder changed before the lock" do
        early_holder = provider_link_member_account("full_control")
        moved_to = provider_link_member_account("read_write")
        provider_record = provider_link_new_provider_account
        AccountProvider.create!(account: early_holder, provider: provider_record)
        target_account = provider_link_admin_account

        ApplicationController.any_instance.stubs(:require_relinkable_provider_account!).with do |provider_account, _target|
          provider_account.account_provider&.account
          AccountProvider.where(provider: provider_record).update_all(account_id: moved_to.id)
          true
        end.returns(true)

        assert_no_enqueued_jobs(only: DestroyJob) do
          assert_no_difference "AccountProvider.count" do
            post provider_link_url(:link_url), params: provider_link_link_params(target_account, provider_record)
          end
        end

        assert_provider_link_refused(:link_existing_account)
        assert_equal moved_to, provider_record.reload.account_provider.account
        refute moved_to.reload.pending_deletion?
      end

      # The same window for the account receiving the link: the admin's share is
      # lowered, or the account goes to another owner, after the first check and
      # while the relink waits for the lock.
      { "their share was lowered" => [ "full_control", ->(target) { AccountShare.where(account: target).update_all(permission: "read_write") } ],
        "it changed owner" => [ :owner, ->(target) { Account.where(id: target.id).update_all(owner_id: users(:family_member).id) } ] }.each do |label, (access, change)|
        test "link_existing_account refuses a relink when the admin lost the target before the lock because #{label}" do
          holder = provider_link_admin_account
          provider_record = provider_link_new_provider_account
          AccountProvider.create!(account: holder, provider: provider_record)
          target_account = access == :owner ? provider_link_admin_account : provider_link_member_account(access)

          ApplicationController.any_instance.stubs(:require_relinkable_provider_account!).with do |*|
            instance_exec(target_account, &change)
            true
          end.returns(true)

          assert_no_enqueued_jobs(only: DestroyJob) do
            assert_no_difference "AccountProvider.count" do
              post provider_link_url(:link_url), params: provider_link_link_params(target_account, provider_record)
            end
          end

          assert_provider_link_refused(:link_existing_account)
          assert_equal holder, provider_record.reload.account_provider.account
          refute holder.reload.pending_deletion?
        end
      end

      { "owns" => :owner, "holds full_control on" => "full_control" }.each do |label, access|
        test "link_existing_account moves a link off an account the admin #{label}" do
          holder = access == :owner ? provider_link_admin_account : provider_link_member_account(access)
          provider_record = provider_link_new_provider_account
          AccountProvider.create!(account: holder, provider: provider_record)
          target_account = provider_link_admin_account

          post provider_link_url(:link_url), params: provider_link_link_params(target_account, provider_record)

          refute_equal I18n.t("accounts.not_authorized"), flash[:alert]
          assert_equal target_account, provider_record.reload.account_provider.account
        end
      end

      # Moving the link needs write access, but deleting the account it leaves
      # behind is the owner's alone (AccountPolicy#destroy?), so the providers
      # that queue that account for deletion must leave a full_control one.
      test "link_existing_account does not queue for deletion an account the admin holds full_control on" do
        holder = provider_link_member_account("full_control")
        provider_record = provider_link_new_provider_account
        AccountProvider.create!(account: holder, provider: provider_record)
        target_account = provider_link_admin_account

        assert_no_enqueued_jobs(only: DestroyJob) do
          post provider_link_url(:link_url), params: provider_link_link_params(target_account, provider_record)
        end

        assert_equal target_account, provider_record.reload.account_provider.account
        refute holder.reload.pending_deletion?
        assert Account.exists?(holder.id)
      end

      # Each linked row's holder is checked against one batched lookup, not a
      # share query per row, and full_control holders still count as writable.
      test "select_existing_account checks linked accounts without a query per account" do
        target_account = provider_link_admin_account
        linked_records = []
        share_queries = lambda do |additional_holders|
          additional_holders.times do
            holder = provider_link_member_account("full_control")
            linked_records << provider_link_new_provider_account
            AccountProvider.create!(account: holder, provider: linked_records.last)
          end
          capture_sql_queries do
            get provider_link_url(:select_url), params: provider_link_params.merge(account_id: target_account.id)
          end.count { |sql| sql.include?(%("account_shares")) }
        end

        with_one_holder = share_queries.call(1)
        assert_response :success
        with_three_holders = share_queries.call(2)
        assert_response :success

        assert_equal with_one_holder, with_three_holders
        if dialog_names_linked
          linked_records.each { |record| assert_select %(input[value="#{record.id}"]), count: 1 }
        end
      end

      test "select_existing_account does not offer accounts linked to an account the admin cannot write" do
        hidden = provider_link_member_account(nil, name: "Hidden member account #{SecureRandom.hex(4)}")
        hidden_record = provider_link_new_provider_account
        AccountProvider.create!(account: hidden, provider: hidden_record)
        visible = provider_link_admin_account(name: "Visible admin account #{SecureRandom.hex(4)}")
        visible_record = provider_link_new_provider_account
        AccountProvider.create!(account: visible, provider: visible_record)
        target_account = provider_link_admin_account

        get provider_link_url(:select_url), params: provider_link_params.merge(account_id: target_account.id)

        assert_response :success
        refute_includes response.body, hidden.name
        assert_select %(input[value="#{hidden_record.id}"]), count: 0
        if dialog_names_linked
          assert_includes response.body, visible.name
          assert_select %(input[value="#{visible_record.id}"]), count: 1
        end
      end
    end
  end

  private
    # Every request goes through here, so `prepare` (stubs for provider API
    # calls the actions make) is in place before each one.
    def provider_link_url(key)
      instance_exec(&provider_link_config[:prepare])
      public_send(provider_link_config[key])
    end

    def provider_link_params
      instance_exec(&provider_link_config[:params])
    end

    def provider_link_link_params(account, provider_record)
      provider_link_params.merge(account_id: account.id, provider_link_config[:provider_param] => provider_record.id)
    end

    def provider_link_new_provider_account
      instance_exec(&provider_link_config[:provider_account])
    end

    def provider_link_admin_account(name: "Admin account #{SecureRandom.hex(4)}")
      account = instance_exec(users(:family_admin), &provider_link_config[:target])
      account.update!(name: name)
      account
    end

    # An account owned by family_member on which family_admin holds exactly
    # `permission` (nil: no share at all).
    def provider_link_member_account(permission, name: "Member account #{SecureRandom.hex(4)}")
      account = instance_exec(users(:family_member), &provider_link_config[:target])
      account.update!(name: name)
      account.account_shares.where(user: users(:family_admin)).destroy_all
      account.share_with!(users(:family_admin), permission: permission) if permission
      actual = account.reload.permission_for(users(:family_admin))
      permission ? assert_equal(permission.to_sym, actual) : assert_nil(actual)
      account
    end

    # The same request for an account the admin holds full_control on goes
    # through: select renders, and link creates the link. Select needs an
    # unlinked provider account to list.
    def assert_provider_link_writable_accepted(action, **request_options)
      account = provider_link_member_account("full_control")
      provider_record = provider_link_new_provider_account

      if action == :select_existing_account
        get provider_link_url(:select_url), params: provider_link_params.merge(account_id: account.id)
        assert_response :success
      else
        assert_difference "AccountProvider.count", 1 do
          post provider_link_url(:link_url), params: provider_link_link_params(account, provider_record), **request_options
        end
        assert_equal account, provider_record.reload.account_provider.account
      end
    end

    # The request for an account the user cannot see gets the same response as
    # the request for an id no account has. A refusal naming permission would
    # tell the two apart. A fresh session for the second request keeps the
    # first one's flash out of it.
    def assert_provider_link_answered_as_missing(account)
      yield account.id
      unshared_answer = [ response.status, response.location, flash[:alert] ]
      reset!
      sign_in users(:family_admin)
      yield SecureRandom.uuid
      missing_answer = [ response.status, response.location, flash[:alert] ]

      assert_equal missing_answer, unshared_answer
      refute_equal I18n.t("accounts.not_authorized"), flash[:alert]
    end

    def assert_provider_link_refused(action = nil)
      assert_redirected_to accounts_path
      scope = provider_link_config[:refused_as_missing]
      expected = scope ? I18n.t("#{scope}.#{action}.no_account_specified") : I18n.t("accounts.not_authorized")
      assert_equal expected, flash[:alert]
    end
end
