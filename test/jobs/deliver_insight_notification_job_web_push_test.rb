require "test_helper"
require Rails.root.join("test/support/web_push_test_helper")

class DeliverInsightNotificationJobWebPushTest < ActiveJob::TestCase
  include WebPushTestHelper

  setup do
    @user = users(:family_admin)
    enable_web_push_preview(@user)
    @insight = insights(:cash_flow_warning)
    @subscription = register_web_push(user: @user)
    WebPush::Client.stubs(:configured?).returns(true)
    @client = mock
    WebPush::Client.stubs(:new).returns(@client)
  end

  test "enqueues only once for a subscription and material insight version" do
    assert_no_enqueued_jobs { PushDelivery.record_for_insight!(@insight) }
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      2.times { PushDelivery.enqueue_insight_deliveries(@insight) }
    end
    assert_equal 1, PushDelivery.where(subscription: @subscription, insight: @insight).count
  end

  test "an enqueue failure is recovered by the recovery sweep" do
    DeliverInsightNotificationJob.stubs(:perform_later).returns(false)
    delivery = enqueue_delivery
    assert_equal "enqueue_failed", delivery.reload.status
    delivery.update_columns(created_at: 2.days.ago)
    DeliverInsightNotificationJob.unstub(:perform_later)
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      RecoverPushDeliveriesJob.perform_now
    end
    assert_equal "pending", delivery.reload.status
    @client.expects(:deliver).returns(:accepted)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    assert_equal "accepted", delivery.reload.status
  end

  test "delivers generic lock screen content and a same origin insight link" do
    delivery = enqueue_delivery
    @client.expects(:deliver).with do |subscription:, payload:|
      subscription.id == @subscription.id &&
        payload[:title] == "Sure" &&
        payload[:body] == I18n.t("web_push.notification.body") &&
        payload[:data][:path] == "/insights#insight_#{@insight.id}" &&
        !payload.to_json.include?(@insight.title) && !payload.to_json.include?(@insight.body)
    end.returns(:accepted)
    2.times { DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id) }
    assert_equal "accepted", delivery.reload.status
  end

  test "carries the unread insight count the lightbulb shows, for the app icon badge" do
    family = @user.family
    other = family.insights.create!(insight_type: "idle_cash", priority: "low", status: "active",
      title: "Other", body: "body", dedup_key: "idle_cash:badge", generated_at: Time.current)
    family.insights.where.not(id: [ @insight.id, other.id ]).update_all(status: "read")
    family.insights.create!(insight_type: "idle_cash", priority: "low", status: "acknowledged",
      title: "Done", body: "body", dedup_key: "idle_cash:badge-done", generated_at: Time.current)
    create_hidden_unread_insight(family)
    assert_equal 2, family.insights.unread.count

    delivery = enqueue_delivery
    @client.expects(:deliver).with do |subscription:, payload:|
      payload[:badge] == 2
    end.returns(:accepted)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  test "a test notification leaves the app icon badge alone" do
    delivery = @subscription.request_test_notification!
    @client.expects(:deliver).with do |subscription:, payload:|
      payload[:body] == I18n.t("web_push.notification.test_body") && !payload.key?(:badge)
    end.returns(:accepted)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  test "localizes the generic payload with the family locale" do
    @insight.family.update!(locale: "de")
    delivery = enqueue_delivery
    @client.expects(:deliver).with do |subscription:, payload:|
      payload[:body] == I18n.t("web_push.notification.body", locale: :de)
    end.returns(:accepted)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  test "a material version can be delivered again without replaying the old version" do
    first = enqueue_delivery
    @insight.increment!(:notification_version)
    PushDelivery.record_for_insight!(@insight.reload)
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      PushDelivery.enqueue_insight_deliveries(@insight.reload)
    end
    assert_equal 2, PushDelivery.where(insight: @insight).count
    @client.expects(:deliver).never
    DeliverInsightNotificationJob.perform_now(push_delivery_id: first.id)
  end

  test "near-limit budget warnings require the opt in" do
    @insight.update!(insight_type: "budget_at_risk", priority: "medium")
    assert_no_enqueued_jobs do
      PushDelivery.record_for_insight!(@insight)
      PushDelivery.enqueue_insight_deliveries(@insight)
    end
    @user.update!(preferences: @user.preferences.merge("push_budget_warnings_enabled" => true))
    PushDelivery.record_for_insight!(@insight)
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      PushDelivery.enqueue_insight_deliveries(@insight)
    end
  end

  test "over-budget warnings notify like any high priority insight" do
    @insight.update!(insight_type: "budget_at_risk", priority: "high")
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      PushDelivery.record_for_insight!(@insight)
      PushDelivery.enqueue_insight_deliveries(@insight)
    end
  end

  test "never sends budget on track or ordinary medium priority insights" do
    @user.update!(preferences: @user.preferences.merge("push_budget_warnings_enabled" => true))
    [ { insight_type: "budget_on_track", priority: "medium" },
      { insight_type: "spending_anomaly", priority: "medium" },
      { insight_type: "budget_at_risk", priority: "low" } ].each do |attributes|
      @insight.update!(attributes)
      assert_no_enqueued_jobs do
        PushDelivery.record_for_insight!(@insight)
        PushDelivery.enqueue_insight_deliveries(@insight)
      end
    end
  end

  test "budget opt out after enqueue prevents delivery" do
    @insight.update!(insight_type: "budget_at_risk", priority: "medium")
    @user.update!(preferences: @user.preferences.merge("push_budget_warnings_enabled" => true))
    delivery = enqueue_delivery
    @user.update!(preferences: @user.preferences.merge("push_budget_warnings_enabled" => false))
    @client.expects(:deliver).never
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  [ { status: "read" }, { status: "dismissed" }, { status: "expired" },
    { metadata: { account_id: "private_account" } }, { family_id: "other_family" } ].each do |attributes|
    test "send rechecks insight eligibility after #{attributes.keys.first} changes to #{attributes.values.first}" do
      delivery = enqueue_delivery
      changed = attributes.deep_dup
      changed[:metadata] = { account_id: accounts(:connected).id } if changed[:metadata]
      changed[:family_id] = families(:empty).id if changed[:family_id]
      @insight.update!(changed)
      @client.expects(:deliver).never
      DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    end
  end

  test "preview opt out after enqueue prevents delivery" do
    delivery = enqueue_delivery
    @user.update!(preferences: {})
    @client.expects(:deliver).never
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  test "deactivating the user after enqueue prevents delivery" do
    delivery = enqueue_delivery
    @user.update_column(:active, false)
    @client.expects(:deliver).never
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  test "expired revoked or replaced sessions cannot receive a queued notification" do
    delivery = enqueue_delivery
    @client.expects(:deliver).never
    @subscription.session.update_columns(updated_at: 31.days.ago)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    @subscription.session.touch
    attributes = @subscription.attributes.symbolize_keys.slice(:endpoint, :p256dh, :auth)
    register_web_push(user: users(:family_member), **attributes)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  test "self hosted mode delivers browser push independently of APNs restrictions" do
    Rails.application.config.stubs(:app_mode).returns("self_hosted".inquiry)
    delivery = enqueue_delivery
    @client.expects(:deliver).returns(:accepted)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    assert_equal "accepted", delivery.reload.status
  end

  test "gone subscriptions are removed after provider rejection" do
    delivery = enqueue_delivery
    @client.expects(:deliver).returns(:gone)
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    assert_not WebPushSubscription.exists?(@subscription.id)
  end

  test "transient failures schedule a bounded retry without marking accepted" do
    delivery = enqueue_delivery
    @client.expects(:deliver).raises(WebPush::Client::TransientError)
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    end
    assert_not_equal "accepted", delivery.reload.status
  end

  test "five transient provider attempts fail terminally and cannot replay" do
    delivery = enqueue_delivery
    clear_enqueued_jobs
    @client.expects(:deliver).raises(WebPush::Client::TransientError).times(5)

    assert_performed_jobs 5, only: DeliverInsightNotificationJob do
      perform_enqueued_jobs only: DeliverInsightNotificationJob do
        DeliverInsightNotificationJob.perform_later(push_delivery_id: delivery.id)
      end
    end

    assert_equal "failed", delivery.reload.status
    assert_no_enqueued_jobs only: DeliverInsightNotificationJob do
      DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
      RecoverPushDeliveriesJob.perform_now
      PushDelivery.enqueue_insight_deliveries(@insight)
    end
    assert_equal "failed", delivery.reload.status
  end

  test "recovered jobs share the provider attempt budget with the interrupted retry chain" do
    delivery = enqueue_delivery
    @client.expects(:deliver).raises(WebPush::Client::TransientError).times(5)
    original_job = DeliverInsightNotificationJob.new(push_delivery_id: delivery.id)
    4.times { original_job.perform_now }
    clear_enqueued_jobs

    travel 16.minutes do
      assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
        RecoverPushDeliveriesJob.perform_now
      end
      DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    end

    assert_equal "failed", delivery.reload.status
    assert_no_enqueued_jobs only: DeliverInsightNotificationJob do
      DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
      RecoverPushDeliveriesJob.perform_now
    end
  end

  test "an interrupted provider call consumes its durable attempt before recovery" do
    delivery = enqueue_delivery
    sequence = sequence("provider calls")
    @client.expects(:deliver).raises(RuntimeError, "Worker interrupted").once.in_sequence(sequence)
    @client.expects(:deliver).raises(WebPush::Client::TransientError).times(4).in_sequence(sequence)

    assert_raises(RuntimeError) do
      DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    end

    travel 16.minutes do
      RecoverPushDeliveriesJob.perform_now
      replacement_job = DeliverInsightNotificationJob.new(push_delivery_id: delivery.id)
      4.times { replacement_job.perform_now }
    end

    assert_equal "failed", delivery.reload.status
  end

  test "an in-flight attempt cannot be duplicated or reclaimed just because its queue claim is old" do
    delivery = enqueue_delivery
    delivery.update!(enqueued_at: 1.hour.ago)
    @client.expects(:deliver).once.with do |**_arguments|
      assert_no_enqueued_jobs only: DeliverInsightNotificationJob do
        RecoverPushDeliveriesJob.perform_now
        DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
      end
      true
    end.returns(:accepted)

    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)

    assert_equal "accepted", delivery.reload.status
    assert_equal 1, delivery.provider_attempts
  end

  test "a gone response does not delete credentials refreshed during provider IO" do
    delivery = enqueue_delivery
    @client.expects(:deliver).with do |**_arguments|
      travel 1.second do
        register_web_push(user: @user, session: @subscription.session, endpoint: @subscription.endpoint)
      end
      true
    end.returns(:gone)

    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)

    assert WebPushSubscription.exists?(@subscription.id)
    assert_equal "rejected", delivery.reload.status
  end

  test "an abandoned pending claim is recovered after fifteen minutes" do
    delivery = enqueue_delivery
    clear_enqueued_jobs
    travel 16.minutes do
      assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
        RecoverPushDeliveriesJob.perform_now
      end
      assert_equal "pending", delivery.reload.status
      assert_operator delivery.enqueued_at, :>, 1.minute.ago
      @client.expects(:deliver).returns(:accepted)
      DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
      assert_equal "accepted", delivery.reload.status
    end
  end

  test "recovery preserves a recent pending claim without queueing it twice" do
    delivery = enqueue_delivery
    assert_no_enqueued_jobs only: DeliverInsightNotificationJob do
      RecoverPushDeliveriesJob.perform_now
    end
    assert_equal "pending", delivery.reload.status
  end

  test "an unclaimed pending delivery is recovered without waiting for the claim timeout" do
    PushDelivery.record_for_insight!(@insight)
    delivery = PushDelivery.find_by!(subscription: @subscription, insight: @insight,
      insight_version: @insight.notification_version)
    assert_nil delivery.enqueued_at
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      RecoverPushDeliveriesJob.perform_now
    end
    assert_equal "pending", delivery.reload.status
    assert_not_nil delivery.enqueued_at
  end

  test "recovery marks newly ineligible pending work skipped" do
    delivery = enqueue_delivery
    clear_enqueued_jobs
    @insight.mark_read!
    @client.expects(:deliver).never
    travel 16.minutes do
      assert_no_enqueued_jobs only: DeliverInsightNotificationJob do
        RecoverPushDeliveriesJob.perform_now
        DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
      end
    end
    assert_equal "skipped", delivery.reload.status
  end

  %w[accepted rejected failed skipped].each do |terminal_status|
    test "recovery and job replays preserve a terminal #{terminal_status} result" do
      delivery = enqueue_delivery
      clear_enqueued_jobs
      delivery.update!(status: terminal_status, enqueued_at: 1.day.ago)
      @client.expects(:deliver).never
      assert_no_enqueued_jobs only: DeliverInsightNotificationJob do
        RecoverPushDeliveriesJob.perform_now
        PushDelivery.enqueue_insight_deliveries(@insight)
        DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
      end
      assert_equal terminal_status, delivery.reload.status
    end
  end

  test "configuration removed after enqueue prevents delivery" do
    delivery = enqueue_delivery
    WebPush::Client.stubs(:configured?).returns(false)
    @client.expects(:deliver).never
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
  end

  test "configuration outages preserve pending attempts until recovery" do
    delivery = enqueue_delivery
    clear_enqueued_jobs
    WebPush::Client.stubs(:configured?).returns(false)
    @client.expects(:deliver).never
    DeliverInsightNotificationJob.perform_now(push_delivery_id: delivery.id)
    assert_equal "pending", delivery.reload.status
    assert_equal 0, delivery.provider_attempts
    travel 16.minutes do
      assert_no_enqueued_jobs { RecoverPushDeliveriesJob.perform_now }
      assert_equal "pending", delivery.reload.status
      WebPush::Client.stubs(:configured?).returns(true)
      assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
        RecoverPushDeliveriesJob.perform_now
      end
    end
  end

  test "configuration outages preserve enqueue failures for later recovery" do
    DeliverInsightNotificationJob.stubs(:perform_later).returns(false)
    delivery = enqueue_delivery
    assert_equal "enqueue_failed", delivery.reload.status
    WebPush::Client.stubs(:configured?).returns(false)
    RecoverPushDeliveriesJob.perform_now
    assert_equal "enqueue_failed", delivery.reload.status
    WebPush::Client.stubs(:configured?).returns(true)
    DeliverInsightNotificationJob.unstub(:perform_later)
    assert_enqueued_jobs 1, only: DeliverInsightNotificationJob do
      RecoverPushDeliveriesJob.perform_now
    end
  end

  private
    # Active, but about an account nobody can see, so the feed hides it.
    def create_hidden_unread_insight(family)
      family.insights.create!(insight_type: "idle_cash", priority: "low", status: "active",
        title: "Hidden", body: "body", dedup_key: "idle_cash:badge-hidden", generated_at: Time.current,
        metadata: { "account_id" => SecureRandom.uuid })
    end

    def enqueue_delivery
      PushDelivery.record_for_insight!(@insight)
      PushDelivery.enqueue_insight_deliveries(@insight)
      PushDelivery.find_by!(subscription: @subscription, insight: @insight,
        insight_version: @insight.notification_version)
    end
end
