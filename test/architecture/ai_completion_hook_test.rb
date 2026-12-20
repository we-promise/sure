require "test_helper"

# The generation outbox reports batches and the run's end through the requester. A replayed step,
# a second copy or a redelivered step must never make the requester hear the end twice.
class AiCompletionHookTest < ActiveJob::TestCase
  include EntriesTestHelper
  class Requester
    include Ai::Requester

    class << self
      attr_accessor :feature, :log

      def from_ai_job(window:, family_id:, **) = new(feature, window, Family.find(family_id))
    end

    def initialize(feature, window, family)
      @feature, @window, @family = feature, window, family
    end

    def ai_generation
      ids = @window.take_matching { _1 }
      return if ids.empty?

      transactions = ids.map { |id| { id:, description: "SHOP #{id}", merchant: nil } }
      AiTestGeneration.new(transactions:, family: @family)
    end

    def apply_ai(result)
      count = result.value[:merchants].size
      self.class.log << [ @feature, :applied, count ]
      count
    end

    def ai_finished(count) = self.class.log << [ @feature, :finished, count ]
    def ai_failed(error) = self.class.log << [ @feature, :failed, error.class ]
  end

  FEATURES = %i[bill_setup categorize detect_merchants enhance_merchants].freeze

  setup do
    Requester.log = []
    Ai::Requesters.stubs(:fetch).returns(Requester)
    @family = families(:dylan_family)
    use_ai_routes
    use_ai_model_settings(batch_size: 2)
  end

  def run_queue
    until enqueued_jobs.empty?
      job = enqueued_jobs.shift
      ActiveJob::Base.execute(job.stringify_keys)
    end
  end

  def ids_for(feature)
    Array.new(3) { |index| Digest::UUID.uuid_v5(Digest::UUID::OID_NAMESPACE, "#{feature}-#{index}") }
  end

  def start_run(feature)
    Requester.feature = feature
    Requester.log = []
    clear_enqueued_jobs
    Ai::GenerationJob.perform_later(feature, ai_run_args(feature, ids: ids_for(feature), family: @family))
  end

  def applied(log, feature) = log.select { |entry| entry[0] == feature && entry[1] == :applied }
  def endings(log, feature) = log.select { |entry| entry[0] == feature && entry[1].in?(%i[finished failed]) }

  test "every registered requester declares its feature and applies AI" do
    Ai::Requesters::CLASSES.each do |feature, name|
      requester = name.constantize

      assert_equal feature, requester.ai_feature
      assert_includes requester.instance_methods, :apply_ai
    end
  end

  test "each feature reports once per applied batch and finishes once per run" do
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }

    FEATURES.each do |feature|
      start_run(feature)
      run_queue

      assert_equal [ 2, 1 ], applied(Requester.log, feature).map { _1.last }, feature
      assert_equal [ [ feature, :finished, 3 ] ], endings(Requester.log, feature), feature
      assert_equal 0, Ai::GenerationRun.count, feature
    end
  end

  test "a failed run tells each feature's requester once" do
    stub_ai(:detect_merchants, raises: Ai::Error::Refused)

    FEATURES.each do |feature|
      start_run(feature)
      run_queue

      assert_empty applied(Requester.log, feature), feature
      assert_equal [ [ feature, :failed, Ai::Error::Refused ] ], endings(Requester.log, feature), feature
      assert_equal 0, Ai::GenerationRun.count, feature
    end
  end

  test "a replayed step requeues the next one without reporting its batch twice" do
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    start_run(:detect_merchants)
    first_step = enqueued_jobs.shift

    ActiveJob::Base.execute(first_step.stringify_keys)
    assert_equal [ [ :detect_merchants, :applied, 2 ] ], Requester.log

    # Sidekiq can redeliver a step after its successor was already queued.
    ActiveJob::Base.execute(first_step.stringify_keys)
    run_queue

    assert_equal [ [ :detect_merchants, :applied, 2 ], [ :detect_merchants, :applied, 1 ],
                   [ :detect_merchants, :finished, 3 ] ], Requester.log
    assert_equal 0, Ai::GenerationRun.count
  end

  test "an outbox-redelivered run still reports ai_finished once" do
    stub_ai(:detect_merchants) { AiTestGeneration.answer(_1) }
    start_run(:detect_merchants)
    Ai::GenerationJob.stubs(:perform_later).returns(false)

    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys)
    assert_equal [ [ :detect_merchants, :applied, 2 ] ], Requester.log

    Ai::GenerationJob.unstub(:perform_later)
    Ai::GenerationRun.update_all(updated_at: 61.minutes.ago)
    Ai::GenerationDeliveryJob.perform_now
    run_queue

    assert_equal [ [ :detect_merchants, :applied, 2 ], [ :detect_merchants, :applied, 1 ],
                   [ :detect_merchants, :finished, 3 ] ], Requester.log
  end

  # The stub requester above can't catch a real one that never moves its window: the run would
  # ask again and never end. Each real requester answers one item once, with a stubbed model.
  test "each real requester asks once, finishes once and leaves no run" do
    Ai::Requesters.unstub(:fetch)
    Setting.stubs(:brand_fetch_client_id).returns("test_client_id")
    Setting.stubs(:brand_fetch_logo_size).returns(40)
    user = users(:family_admin)
    account = @family.accounts.create!(name: "Hook test", balance: 100, currency: "USD", accountable: Depository.new)
    @family.categories.create!(name: "Hook category")

    starts = {
      bill_setup: lambda {
        entry = create_transaction(account:, name: "GYM MEMBERSHIP", amount: 40)
        suggestion = @family.recurring_transaction_suggestions.create!(user:, entry:, mode: :fill)
        Ai::GenerationRun.enqueue(:bill_setup, family: @family, ids: [ suggestion.id ], id: suggestion.id)
      },
      categorize: -> { @family.auto_categorize_transactions_later(Transaction.where(id: create_transaction(account:, name: "SHOP").transaction.id)) },
      detect_merchants: -> { @family.auto_detect_transaction_merchants_later(Transaction.where(id: create_transaction(account:, name: "CAFE").transaction.id)) },
      enhance_merchants: lambda {
        merchant = ProviderMerchant.create!(source: "lunchflow", name: "Hook Shop", provider_merchant_id: "lf_hook_shop")
        create_transaction(account:, name: "Hook Shop purchase", merchant:)
        ProviderMerchant::Enhancer.enhance_later(@family)
      },
      extract_purchase: lambda {
        purchase = Purchase.create!(family: @family, user:, source: :email, status: :processing)
        purchase.original_email.attach(io: file_fixture("purchase_emails/amazon_manual_forward.eml").open, filename: "order.eml",
                                       content_type: "message/rfc822")
        Ai::GenerationRun.enqueue(:extract_purchase, family: @family, ids: [ purchase.id ])
      },
      scan_receipt: lambda {
        photo = Rack::Test::UploadedFile.new(file_fixture("receipts/rotated.jpg"), "image/jpeg")
        ReceiptScan.create_from_upload!(family: @family, user:, account:, uploads: [ photo ])
      }
    }
    assert_equal Ai::Requesters::CLASSES.keys.sort, starts.keys.sort, "every requester is driven here"

    starts.each do |feature, start|
      requester = Ai::Requesters.fetch(feature)
      requester.any_instance.expects(:ai_finished).once
      requester.any_instance.expects(:ai_failed).never
      requests = stub_ai(feature) { |request| empty_answer(feature, request) }
      clear_enqueued_jobs

      start.call
      steps = 0
      until enqueued_jobs.empty?
        job = enqueued_jobs.shift
        steps += 1 if job[:job] == Ai::GenerationJob
        ActiveJob::Base.execute(job.stringify_keys)
      end

      assert_equal 1, steps, "#{feature}: a requester that doesn't move its window asks for a second step"
      assert_equal 1, requests.size, feature
      assert_equal 0, Ai::GenerationRun.count, feature
      requester.any_instance.unstub(:ai_finished, :ai_failed)
    end
  end

  private
    # A valid answer that proposes nothing, in each feature's schema.
    def empty_answer(feature, request)
      case feature
      when :bill_setup
        %i[name amount frequency day_of_month weekday month_of_year category_name bill_type autopay confidence rationale].index_with(nil)
      when :categorize
        { categorizations: request_ids(request, :categorizations, :transaction_id).map { { transaction_id: _1, category_name: nil } } }
      when :detect_merchants
        { merchants: request_ids(request, :merchants, :transaction_id).map { { transaction_id: _1, business_name: nil, business_url: nil } } }
      when :enhance_merchants
        { merchants: request_ids(request, :merchants, :merchant_id).map { { merchant_id: _1, business_url: nil } } }
      when :extract_purchase
        { is_order: false, not_order_reason: "A newsletter", merchant: nil, order_number: nil, order_date: nil, currency: nil, total: nil,
          shipping_cost: nil, discount_total: nil, payment_method: "unknown", items: [], receipt_files: [] }
      when :scan_receipt
        { document_kind: "other", merchant: nil, nip: nil, date: nil, due_date: nil, total: nil, currency: nil,
          payment_method: "unknown", vat_breakdown: [], line_items: [] }
      end
    end

    def request_ids(request, list, key) = request.schema.dig(:properties, list, :items, :properties, key, :enum)
end
