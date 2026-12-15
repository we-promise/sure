require "test_helper"

class PurchasesMailboxTest < ActionMailbox::TestCase
  include ActionMailer::TestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    PurchaseInbox.stubs(:config).returns(PurchaseInbox::Config.new(
      enabled: true, host: "imap.example.com", port: 993, ssl: true, username: "orders@example.com",
      password: "secret", folder: "INBOX", processed_folder: "Sure/Processed", shop_domains: [ "amazon.com" ],
      authserv_id: "mx.google.com", require_sender_auth: true
    ))
  end

  test "a routed, authenticated email creates a processing purchase and starts reading it" do
    purchase = nil
    assert_enqueued_with(job: Ai::GenerationJob) do
      inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
      assert inbound.delivered?
      purchase = Purchase.order(:created_at).last
    end

    assert_equal "processing", purchase.status
    assert_equal "email", purchase.source
    assert_equal @user, purchase.user
    assert_equal @user.family, purchase.family
    assert purchase.original_email.attached?
    assert_equal "message/rfc822", purchase.original_email.content_type
    assert_includes purchase.original_email.download, "Order Total: $249.99"
  end

  test "an email whose original can't be stored leaves no purchase behind" do
    ActiveStorage::Attached::One.any_instance.stubs(:attach).raises(ActiveStorage::IntegrityError)

    assert_no_difference "Purchase.count" do
      assert_raises(ActiveStorage::IntegrityError) do
        receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
      end
    end
  end

  test "a purchase goes to the family its owner is in when it's created" do
    stale = User.find(@user.id)
    PurchaseInbox::SenderResolver.any_instance.stubs(:result)
      .returns(PurchaseInbox::SenderResolver::Result.new(user: stale, route_kind: :sender, reason: nil))
    other_family = families(:empty)
    User.where(id: @user.id).update_all(family_id: other_family.id)

    receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    assert_equal other_family, Purchase.order(:created_at).last.family
  end

  test "routing the same email again reuses its purchase" do
    inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    assert_no_difference "Purchase.count" do
      inbound.pending!
      inbound.route
    end
    assert_equal 1, Purchase.where(inbound_email_message_id: inbound.message_id).count
  end

  test "routing again an email still waiting in its run doesn't start a second one" do
    inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    assert_no_difference -> { Ai::GenerationRun.count } do
      inbound.pending!
      inbound.route
    end
    assert_equal 1, Ai::GenerationRun.where(feature: "extract_purchase").count
  end

  test "routing again a purchase still processing with no run left reads it again" do
    inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
    Ai::GenerationRun.where(feature: "extract_purchase").destroy_all

    assert_enqueued_with(job: Ai::GenerationJob) do
      inbound.pending!
      inbound.route
    end
  end

  test "a routing that reopened a purchase leaves it to the run another routing started meanwhile" do
    inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
    # The other routing's run, started after this one's reopen found none.
    PurchasesMailbox.any_instance.stubs(:reopen).returns(true)

    assert_no_difference -> { Ai::GenerationRun.where(feature: "extract_purchase").count } do
      inbound.pending!
      inbound.route
    end
  end

  test "a routing that finds the purchase created by another routing meanwhile leaves it to that one" do
    first = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
    second = create_inbound_email_from_source(fixture("amazon_manual_forward.eml").sub(/^Subject: /, "X-Copy: 1\nSubject: "))
    second.update_column(:message_id, first.message_id)
    PurchasesMailbox.any_instance.stubs(:previous_purchase).returns(nil).then.returns(Purchase.last)

    assert_no_difference [ -> { Purchase.count }, -> { Ai::GenerationRun.count } ] do
      second.route
    end
  end

  test "an email without a Message-ID reuses its purchase when routed again" do
    inbound = create_inbound_email_from_source(fixture("amazon_manual_forward.eml").sub(/^Message-ID: .*\n/, ""))
    inbound.route
    Ai::GenerationRun.where(feature: "extract_purchase").destroy_all

    assert_no_difference -> { Purchase.count } do
      inbound.reload.pending!
      inbound.route
    end
    assert Purchase.find_by!(inbound_email_message_id: inbound.message_id).processing?
  end

  # Another routing of the same email that finds the purchase must find its file too.
  test "an original that can't be uploaded leaves no purchase behind, and routing again stores it" do
    inbound = create_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
    ActiveStorage::Blob.any_instance.stubs(:upload_without_unfurling).raises(StandardError, "storage down")

    assert_enqueued_with(job: ActiveStorage::PurgeJob) do
      assert_raises(StandardError) { inbound.route }
    end
    assert_not Purchase.exists?(inbound_email_message_id: inbound.message_id)

    ActiveStorage::Blob.any_instance.unstub(:upload_without_unfurling)
    assert_enqueued_with(job: Ai::GenerationJob) do
      inbound.reload.pending!
      inbound.route
    end
    purchase = Purchase.find_by!(inbound_email_message_id: inbound.message_id)
    assert purchase.processing?
    assert_equal inbound.source, purchase.original_email.download
  end

  test "a missing original that can't be stored again fails the purchase, and routing again recovers it" do
    inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
    purchase = Purchase.find_by!(inbound_email_message_id: inbound.message_id)
    purchase.original_email.purge
    purchase.update!(status: :failed)
    Ai::GenerationRun.where(feature: "extract_purchase").destroy_all
    ActiveStorage::Blob.any_instance.stubs(:upload_without_unfurling).raises(StandardError, "storage down")

    assert_raises(StandardError) do
      inbound.reload.pending!
      inbound.route
    end
    purchase.reload
    assert purchase.failed?
    assert_match "storage down", purchase.error
    assert_not purchase.original_email.attached?

    ActiveStorage::Blob.any_instance.unstub(:upload_without_unfurling)
    assert_enqueued_with(job: Ai::GenerationJob) do
      inbound.reload.pending!
      inbound.route
    end
    assert purchase.reload.processing?
    assert_equal inbound.source, purchase.original_email.download
  end

  test "the purchase keeps the email's subject before it is read" do
    inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    assert_equal inbound.mail.subject, Purchase.find_by!(inbound_email_message_id: inbound.message_id).ai_metadata["subject"]
  end

  test "a retry that finds its purchase read meanwhile leaves it alone" do
    inbound = receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))
    purchase = Purchase.find_by!(inbound_email_message_id: inbound.message_id)
    purchase.update!(status: :failed)
    stale = Purchase.find(purchase.id)
    purchase.update!(status: :awaiting_payment)
    PurchasesMailbox.any_instance.stubs(:previous_purchase).returns(stale)

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      inbound.reload.pending!
      inbound.route
    end
    assert purchase.reload.awaiting_payment?
  end

  test "a purchase whose reading can't be queued waits in its run for delivery" do
    Ai::GenerationJob.stubs(:perform_later).raises(RedisClient::CannotConnectError)

    receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    purchase = Purchase.order(:created_at).last
    assert purchase.processing?
    assert Ai::GenerationRun.find_by!(family: purchase.family, feature: "extract_purchase").next_job.present?
  end

  test "a purchase whose run can't be saved is failed, so it can be read again" do
    Ai::GenerationRun.stubs(:enqueue).raises(ActiveRecord::StatementInvalid, "db down")

    receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    purchase = Purchase.order(:created_at).last
    assert purchase.failed?
    assert purchase.original_email.attached?
  end

  test "a run that can't be saved doesn't fail a purchase another routing's run reads meanwhile" do
    Ai::GenerationRun.stubs(:enqueue).raises(ActiveRecord::StatementInvalid, "db down")
    # Not read when this routing checked; the other routing's run started before the failure is recorded.
    PurchasesMailbox.any_instance.stubs(:being_read?).returns(false).then.returns(true)

    receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    purchase = Purchase.order(:created_at).last
    assert purchase.processing?
    assert_nil purchase.error
  end

  test "an automatically forwarded order to a plus address is accepted" do
    assert_difference -> { Purchase.count }, 1 do
      receive_inbound_email_from_source(fixture("amazon_auto_forward.eml"))
    end
  end

  test "an email for a deactivated user is bounced silently and logged" do
    @user.update_column(:active, false)

    assert_no_enqueued_emails do
      assert_no_difference -> { Purchase.count } do
        assert receive_inbound_email_from_source(fixture("amazon_manual_forward.eml")).bounced?
      end
    end
    assert_equal "inactive", DebugLogEntry.where(source: "PurchasesMailbox").last.metadata["reason"]
  end

  test "an unknown sender is bounced silently and logged" do
    raw = fixture("amazon_manual_forward.eml").sub("From: Bob Dylan <bob@bobdylan.com>", "From: someone@example.com")

    assert_no_enqueued_emails do
      assert_no_difference -> { Purchase.count } do
        inbound = receive_inbound_email_from_source(raw)
        assert inbound.bounced?
      end
    end

    entry = DebugLogEntry.where(source: "PurchasesMailbox").last
    assert_equal "unknown_sender", entry.metadata["reason"]
    assert_equal "someone@example.com", entry.metadata["from"]
    assert_equal "Fwd: Your Amazon.com order #112-1234567-1234567", entry.metadata["subject"]
  end

  test "failed authentication bounces and logs the reason" do
    raw = fixture("amazon_manual_forward.eml").gsub("dmarc=pass", "dmarc=fail").gsub("dkim=pass", "dkim=fail")

    inbound = receive_inbound_email_from_source(raw)

    assert inbound.bounced?
    assert_equal "sender_not_authenticated", DebugLogEntry.where(source: "PurchasesMailbox").last.metadata["reason"]
  end

  test "a user without preview features gets one notice a day and nothing is created" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    assert_no_difference -> { Purchase.count } do
      assert_enqueued_email_with PurchaseMailer, :preview_required, params: { user: @user } do
        assert receive_inbound_email_from_source(fixture("amazon_manual_forward.eml")).bounced?
      end
      assert_no_enqueued_emails do
        receive_inbound_email_from_source(fixture("amazon_manual_forward.eml").sub(/Message-ID: <[^>]+>/, "Message-ID: <second@fixture.example>"))
      end
    end
  end

  test "a daily notice that couldn't be queued is tried again with the next email" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    ActionMailer::Parameterized::MessageDelivery.any_instance.stubs(:deliver_later).raises(RedisClient::CannotConnectError).then.returns(true)

    assert receive_inbound_email_from_source(fixture("amazon_manual_forward.eml")).bounced?
    assert_nil @user.reload.preferences["purchase_inbox_preview_notice_on"]

    receive_inbound_email_from_source(fixture("amazon_manual_forward.eml").sub(/Message-ID: <[^>]+>/, "Message-ID: <second@fixture.example>"))
    assert_equal Date.current.iso8601, @user.reload.preferences["purchase_inbox_preview_notice_on"]
  end

  test "the daily notice keeps preferences changed since the sender was looked up" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    stale = User.find(@user.id)
    PurchaseInbox::SenderResolver.any_instance.stubs(:result)
      .returns(PurchaseInbox::SenderResolver::Result.new(user: stale, route_kind: :sender, reason: nil))
    User.where(id: @user.id).update_all(preferences: stale.preferences.merge("show_sidebar" => false))

    receive_inbound_email_from_source(fixture("amazon_manual_forward.eml"))

    preferences = @user.reload.preferences
    assert_equal false, preferences["show_sidebar"]
    assert_equal Date.current.iso8601, preferences["purchase_inbox_preview_notice_on"]
  end

  private
    def fixture(name)
      file_fixture("purchase_emails/#{name}").read
    end
end
