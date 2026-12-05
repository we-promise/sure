require "test_helper"

class Family::AutoMerchantDetectorTest < ActiveSupport::TestCase
  include EntriesTestHelper, ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @account = @family.accounts.create!(name: "Rule test", balance: 100, currency: "USD", accountable: Depository.new)
    use_ai_routes
    Setting.stubs(:brand_fetch_client_id).returns("123")
    Setting.stubs(:brand_fetch_logo_size).returns(40)
  end

  test "auto detects transaction merchants" do
    txn1 = create_transaction(account: @account, name: "McDonalds").transaction
    txn2 = create_transaction(account: @account, name: "Chipotle").transaction
    txn3 = create_transaction(account: @account, name: "generic").transaction

    provider_response = { merchants: [
      { transaction_id: txn1.id, business_name: "McDonalds", business_url: "mcdonalds.com" },
      { transaction_id: txn2.id, business_name: "Chipotle", business_url: "chipotle.com" },
      { transaction_id: txn3.id, business_name: nil, business_url: nil }
    ] }

    stub_ai(:detect_merchants, returns: provider_response)

    assert_difference "DataEnrichment.count", 2 do
      detect(@family, [ txn1.id, txn2.id, txn3.id ])
    end

    assert_equal "McDonalds", txn1.reload.merchant.name
    assert_equal "Chipotle", txn2.reload.merchant.name
    assert_equal "https://cdn.brandfetch.io/mcdonalds.com/icon/fallback/lettermark/w/40/h/40?c=123", txn1.reload.merchant.logo_url
    assert_equal "https://cdn.brandfetch.io/chipotle.com/icon/fallback/lettermark/w/40/h/40?c=123", txn2.reload.merchant.logo_url
    assert_nil txn3.reload.merchant

    # After auto-detection, only successfully detected transactions are locked
    # txn3 remains enrichable since it didn't get a merchant (allows retry)
    assert_equal 1, @account.transactions.reload.enrichable(:merchant_id).count
  end

  test "an invalid AI merchant name leaves that transaction unassigned without failing the batch" do
    invalid_txn = create_transaction(account: @account, name: "Weird").transaction
    valid_txn = create_transaction(account: @account, name: "Chipotle").transaction

    provider_response = { merchants: [
      { transaction_id: invalid_txn.id, business_name: Merchant::NO_MERCHANT_FILTER_VALUE, business_url: "weird.test" },
      { transaction_id: valid_txn.id, business_name: "Chipotle", business_url: "chipotle.com" }
    ] }
    stub_ai(:detect_merchants, returns: provider_response)

    detect(@family, [ invalid_txn.id, valid_txn.id ])

    assert_nil invalid_txn.reload.merchant
    assert_equal "Chipotle", valid_txn.reload.merchant.name
  end

  test "a family merchant deleted while the AI answers isn't assigned by its stale id" do
    merchant = @family.merchants.create!(name: "Chipotle")
    txn = create_transaction(account: @account, name: "Chipotle burrito").transaction
    detector = Family::AutoMerchantDetector.new(@family, transaction_ids: [ txn.id ])
    detector.ai_generation   # reads the family's merchants
    merchant.destroy!

    detector.apply_ai(Ai::Result.new(value: { merchants: [ { transaction_id: txn.id, business_name: "Chipotle", business_url: "chipotle.com" } ] }))

    assert_equal "Chipotle", txn.reload.merchant.name
    assert_not_equal merchant.id, txn.merchant_id
  end

  # Regression: issue #3842. A family could previously get a globally-shared
  # ProviderMerchant created from LLM-extracted data derived from its own
  # transaction name/notes, which every other family could then match/reuse.
  test "creates a family-scoped merchant instead of a shared ProviderMerchant" do
    txn = create_transaction(account: @account, name: "Sushi Place").transaction

    provider_response = { merchants: [
      { transaction_id: txn.id, business_name: "Sushi Place", business_url: "sushiplace.example" }
    ] }
    stub_ai(:detect_merchants, returns: provider_response)

    assert_no_difference "ProviderMerchant.count" do
      detect(@family, [ txn.id ])
    end

    merchant = txn.reload.merchant
    assert_instance_of FamilyMerchant, merchant
    assert_equal @family, merchant.family
    assert_equal "Sushi Place", merchant.name
  end

  test "creates the family merchant through FamilyMerchant.find_or_create_with_name" do
    txn = create_transaction(account: @account, name: "Sushi Place").transaction
    merchant = @family.merchants.create!(name: "Sushi Place")

    provider_response = { merchants: [
      { transaction_id: txn.id, business_name: "Sushi Place", business_url: "sushiplace.example" }
    ] }
    stub_ai(:detect_merchants, returns: provider_response)
    Family::AutoMerchantDetector.any_instance.stubs(:find_matching_user_merchant).returns(nil)
    FamilyMerchant.expects(:find_or_create_with_name)
                  .with(@family, "Sushi Place", website_url: "sushiplace.example")
                  .returns([ merchant, false ])
                  .once

    detect(@family, [ txn.id ])

    assert_equal merchant, txn.reload.merchant
  end

  test "does not let one family's transaction text create or reuse another family's AI merchant" do
    other_family = families(:empty)
    other_account = other_family.accounts.create!(name: "Other", balance: 100, currency: "USD", accountable: Depository.new)

    txn1 = create_transaction(account: @account, name: "Shared Name Co").transaction
    txn2 = create_transaction(account: other_account, name: "Shared Name Co").transaction

    response1 = { merchants: [
      { transaction_id: txn1.id, business_name: "Shared Name Co", business_url: "sharedname.example" }
    ] }
    response2 = { merchants: [
      { transaction_id: txn2.id, business_name: "Shared Name Co", business_url: "sharedname.example" }
    ] }
    stub_ai(:detect_merchants, returns: response1)
    detect(@family, [ txn1.id ])

    stub_ai(:detect_merchants, returns: response2)
    detect(other_family, [ txn2.id ])

    merchant1 = txn1.reload.merchant
    merchant2 = txn2.reload.merchant

    assert_instance_of FamilyMerchant, merchant1
    assert_instance_of FamilyMerchant, merchant2
    assert_not_equal merchant1.id, merchant2.id
    assert_equal @family, merchant1.family
    assert_equal other_family, merchant2.family
  end

  # Legacy AI-sourced ProviderMerchants were created from some family's own
  # transaction text, so another family must not pick them up by url or name.
  test "does not reuse another family's legacy AI provider merchant" do
    legacy = ProviderMerchant.create!(name: "Crafted Co", source: "ai", website_url: "crafted.example")
    txn = create_transaction(account: @account, name: "Crafted Co purchase").transaction

    provider_response = { merchants: [
      { transaction_id: txn.id, business_name: "Crafted Co", business_url: "crafted.example" }
    ] }
    stub_ai(:detect_merchants, returns: provider_response)

    detect(@family, [ txn.id ])

    merchant = txn.reload.merchant
    assert_instance_of FamilyMerchant, merchant
    assert_not_equal legacy.id, merchant.id
  end

  test "reuses an AI provider merchant this family already uses" do
    mine = ProviderMerchant.create!(name: "Mine Co", source: "ai", website_url: "mine.example")
    used = create_transaction(account: @account, name: "Earlier Mine Co").transaction
    used.update!(merchant: mine)
    txn = create_transaction(account: @account, name: "Mine Co purchase").transaction

    provider_response = { merchants: [
      { transaction_id: txn.id, business_name: "Mine Co", business_url: "mine.example" }
    ] }
    stub_ai(:detect_merchants, returns: provider_response)

    assert_no_difference [ "ProviderMerchant.count", "FamilyMerchant.count" ] do
      detect(@family, [ txn.id ])
    end

    assert_equal mine.id, txn.reload.merchant.id
  end

  test "still reuses an existing shared provider merchant by website" do
    known = ProviderMerchant.create!(name: "Known Co", source: "plaid", website_url: "known.example")
    txn = create_transaction(account: @account, name: "Known Co purchase").transaction

    provider_response = { merchants: [
      { transaction_id: txn.id, business_name: "Known Co", business_url: "known.example" }
    ] }
    stub_ai(:detect_merchants, returns: provider_response)

    assert_no_difference [ "ProviderMerchant.count", "FamilyMerchant.count" ] do
      detect(@family, [ txn.id ])
    end

    assert_equal known.id, txn.reload.merchant.id
  end

  test "enhancing a provider merchant keeps its provider-supplied logo" do
    provider_logo = "https://plaid-merchant-logos.plaid.com/coffee_shop.png"
    merchant = ProviderMerchant.create!(source: "plaid", name: "Coffee Shop", logo_url: provider_logo)
    txn = create_transaction(account: @account, name: "COFFEE SHOP 123", merchant: merchant).transaction

    provider_response = { merchants: [
      { transaction_id: txn.id, business_name: "Coffee Shop", business_url: "https://www.coffeeshop.com" }
    ] }

    stub_ai(:detect_merchants, returns: provider_response)

    detect(@family, [ txn.id ])

    merchant.reload
    assert_equal "https://www.coffeeshop.com", merchant.website_url
    assert_equal provider_logo, merchant.logo_url
  end

  test "locking the merchant keeps a category lock the user saved during detection" do
    merchant = ProviderMerchant.create!(source: "plaid", name: "Gas Station")
    entry = create_transaction(account: @account, name: "GAS 77", merchant: merchant)
    txn = entry.transaction

    provider_response = provider_success_response([
      AutoDetectedMerchant.new(transaction_id: txn.id, business_name: "Gas Station", business_url: "gasstation.example")
    ])
    @llm_provider.expects(:auto_detect_merchants).returns(provider_response).once

    detector = Family::AutoMerchantDetector.new(@family, transaction_ids: [ txn.id ])
    # The user categorizes the transaction after the detector loaded it.
    detector.expects(:enhance_provider_merchant).with { |*|
      user_entry = Entry.find(entry.id)
      user_entry.save_and_lock_attributes { user_entry.transaction.update(category: categories(:food_and_drink)) }
    }.returns(true)

    detector.auto_detect

    txn.reload
    assert txn.locked?(:merchant_id)
    assert txn.locked?(:category_id)
  end

  test "enhancing a provider merchant without a logo builds the logo from the website's domain" do
    merchant = ProviderMerchant.create!(source: "plaid", name: "Book Store")
    txn = create_transaction(account: @account, name: "BOOK STORE 42", merchant: merchant).transaction

    provider_response = { merchants: [
      { transaction_id: txn.id, business_name: "Book Store", business_url: "https://www.bookstore.com" }
    ] }

    stub_ai(:detect_merchants, returns: provider_response)

    detect(@family, [ txn.id ])

    assert_equal "https://cdn.brandfetch.io/bookstore.com/icon/fallback/lettermark/w/40/h/40?c=123", merchant.reload.logo_url
  end

  test "sends the transactions and the family's merchants through the detect_merchants prompt" do
    @family.merchants.create!(name: "Known Diner")
    txn = create_transaction(account: @account, name: "KNOWN DINER 12").transaction
    requests = stub_ai(:detect_merchants, returns: { merchants: [] })

    detect(@family, [ txn.id ])

    assert_includes requests.first.input, txn.id
    assert_includes requests.first.input, "Known Diner"
    assert_includes requests.first.instructions, "auto-detecting business names and website URLs"
  end

  # Drift bug 3: a provider failure used to return 0 without a trace.
  test "a failure fails the rule run's job and is logged" do
    txn = create_transaction(account: @account, name: "Chipotle").transaction
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 1,
                               transactions_queued: 1, executed_at: Time.current)
    stub_ai(:detect_merchants, raises: Ai::Error::Refused.new("bad request", status: 400))

    assert_difference -> { DebugLogEntry.where(category: "merchant_detection", level: "error").count }, 1 do
      Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: [ txn.id ], family: @family, rule_run_id: rule_run.id))
    end
    assert_equal "failed", rule_run.reload.status
  end

  test "a rule run counts its transactions down per batch and completes once" do
    use_ai_model_settings(batch_size: 2)
    ids = 5.times.map { |i| create_transaction(account: @account, name: "Shop #{i}").transaction.id }
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 0,
                               transactions_queued: 5, executed_at: Time.current)
    rule_run.await_ai!(5)
    stub_ai(:detect_merchants) do |request|
      batch = request.schema.dig(:properties, :merchants, :items, :properties, :transaction_id, :enum)
      { merchants: batch.map { { transaction_id: _1, business_name: "Shop", business_url: "shop.example" } } }
    end

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ids, family: @family, rule_run_id: rule_run.id))
    progress = []
    until enqueued_jobs.empty?
      ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys)
      progress << rule_run.reload.slice(:transactions_awaiting_ai, :transactions_modified, :status).values
    end

    assert_equal [ [ 3, 2, "pending" ], [ 1, 4, "pending" ], [ 0, 5, "success" ] ], progress
    assert_equal 0, rule_run.pending_jobs_count
  end

  test "a deadlock while completing rolls the last step back, so its retry counts the batch once and the other action is still awaited" do
    ids = 2.times.map { |i| create_transaction(account: @account, name: "Shop #{i}").transaction.id }
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 0,
                               transactions_queued: 2, executed_at: Time.current)
    rule_run.await_ai!(2)   # this action's transactions
    rule_run.await_ai!(2)   # another AI action on the same run, not run yet
    stub_ai(:detect_merchants) do |request|
      batch = request.schema.dig(:properties, :merchants, :items, :properties, :transaction_id, :enum)
      { merchants: batch.map { { transaction_id: _1, business_name: "Shop", business_url: "shop.example" } } }
    end
    calls = 0
    real_complete_job = RuleRun.instance_method(:complete_job!)
    RuleRun.define_method(:complete_job!) do |**kwargs|   # deadlocks once, then completes for real
      calls += 1
      raise ActiveRecord::Deadlocked, "deadlock detected" if calls == 1

      real_complete_job.bind_call(self, **kwargs)
    end

    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ids, family: @family, rule_run_id: rule_run.id))
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) until enqueued_jobs.empty?

    assert_equal 2, calls
    assert_equal [ 2, 1 ], rule_run.reload.values_at(:transactions_awaiting_ai, :pending_jobs_count)
  ensure
    RuleRun.define_method(:complete_job!, real_complete_job) if real_complete_job
  end

  test "a give-up whose failure record deadlocks rolls the release back, so the retry releases once" do
    ids = 2.times.map { |i| create_transaction(account: @account, name: "Shop #{i}").transaction.id }
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 0,
                               transactions_queued: 2, executed_at: Time.current)
    rule_run.await_ai!(2)   # this action's transactions
    rule_run.await_ai!(2)   # another AI action on the same run, not run yet
    stub_ai(:detect_merchants, raises: Ai::Error::Refused)
    calls = 0
    real_fail_job = RuleRun.instance_method(:fail_job!)
    RuleRun.define_method(:fail_job!) do |**kwargs|   # deadlocks once, then records the failure for real
      calls += 1
      raise ActiveRecord::Deadlocked, "deadlock detected" if calls == 1

      real_fail_job.bind_call(self, **kwargs)
    end
    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ids, family: @family, rule_run_id: rule_run.id))
    job = enqueued_jobs.shift.stringify_keys

    assert_raises(ActiveRecord::Deadlocked) { ActiveJob::Base.execute(job) }
    ActiveJob::Base.execute(job)   # Sidekiq's retry

    assert_equal [ 2, 1, "failed" ], rule_run.reload.values_at(:transactions_awaiting_ai, :pending_jobs_count, :status)
  ensure
    RuleRun.define_method(:fail_job!, real_fail_job) if real_fail_job
  end

  test "a next job lost with its worker is left for delivery, which carries the run on once" do
    use_ai_model_settings(batch_size: 1)
    ids = 3.times.map { |i| create_transaction(account: @account, name: "Shop #{i}").transaction.id }
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 0,
                               transactions_queued: 3, executed_at: Time.current)
    rule_run.await_ai!(3)   # this action's transactions
    rule_run.await_ai!(2)   # another AI action on the same run, not run yet
    stub_ai(:detect_merchants) do |request|
      batch = request.schema.dig(:properties, :merchants, :items, :properties, :transaction_id, :enum)
      { merchants: batch.map { { transaction_id: _1, business_name: "Shop", business_url: "shop.example" } } }
    end
    Ai::GenerationJob.perform_later(:detect_merchants, ai_run_args(:detect_merchants, ids: ids, family: @family, rule_run_id: rule_run.id))
    first = enqueued_jobs.shift.stringify_keys
    ActiveJob::Base.execute(first)   # step 0 commits one transaction; its next job is lost with the worker
    enqueued_jobs.clear
    assert_equal 4, rule_run.reload.transactions_awaiting_ai

    Ai::GenerationJob.any_instance.stubs(:enqueue).returns(false)
    ActiveJob::Base.execute(first)   # the replay doesn't queue step 1: it stays in the run's next_job

    assert_equal [ 4, 2, "pending" ], rule_run.reload.values_at(:transactions_awaiting_ai, :pending_jobs_count, :status)
    Ai::GenerationJob.any_instance.unstub(:enqueue)
    Ai::GenerationRun.update_all(updated_at: 2.hours.ago)
    Ai::GenerationDeliveryJob.perform_now
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) until enqueued_jobs.empty?

    assert_equal [ 2, 1, "pending" ], rule_run.reload.values_at(:transactions_awaiting_ai, :pending_jobs_count, :status),
                 "only the other action's job is left"
    assert_equal 0, Ai::GenerationRun.count
  end

  test "a batch whose progress can't be recorded is rolled back, so its retry counts every change" do
    txn = create_transaction(account: @account, name: "McDonalds").transaction
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 0,
                               transactions_queued: 1, executed_at: Time.current)
    rule_run.await_ai!(1)
    stub_ai(:detect_merchants, returns: { merchants: [ { transaction_id: txn.id, business_name: "McDonalds", business_url: "mcdonalds.com" } ] })
    RuleRun.any_instance.stubs(:ai_handled!).raises(ActiveRecord::Deadlocked, "deadlock")

    assert_enqueued_with(job: Ai::GenerationJob) do
      Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: [ txn.id ], family: @family, rule_run_id: rule_run.id))
    end

    assert_nil txn.reload.merchant
    assert_not txn.locked?(:merchant_id)
  end

  test "a batch whose transaction rolls back is released when the job gives up, so the run can finish" do
    txn = create_transaction(account: @account, name: "Chipotle burrito").transaction
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 0,
                               transactions_queued: 1, executed_at: Time.current)
    rule_run.await_ai!(1)
    detector = Family::AutoMerchantDetector.new(@family, transaction_ids: [ txn.id ], rule_run:)
    detector.ai_generation
    answer = Ai::Result.new(value: { merchants: [ { transaction_id: txn.id, business_name: "Chipotle", business_url: "chipotle.com" } ] })

    ActiveRecord::Base.transaction do
      detector.apply_ai(answer)
      raise ActiveRecord::Rollback   # the commit fails after the batch reported itself
    end
    detector.ai_failed(StandardError.new("the batch didn't commit"))

    assert_equal 0, rule_run.reload.transactions_awaiting_ai
  end

  # #5709: without a family admin's AI switch nothing is sent, and the rule run says why.
  test "sends nothing while no family admin has turned AI on, and the rule run fails" do
    @family.users.update_all(ai_enabled: false)
    txns = 2.times.map { |i| create_transaction(account: @account, name: "Shop #{i}").transaction }
    rule_run = RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "pending", pending_jobs_count: 0,
                               transactions_queued: txns.size, executed_at: Time.current).tap { _1.await_ai!(txns.size) }
    requests = stub_ai(:detect_merchants) { flunk "sent without consent" }

    Ai::GenerationRun.enqueue(:detect_merchants, family: @family, ids: txns.map(&:id), rule_run_id: rule_run.id)
    ActiveJob::Base.execute(enqueued_jobs.shift.stringify_keys) until enqueued_jobs.empty?

    assert_empty requests
    assert_equal [ 0, 0, "failed" ], rule_run.reload.values_at(:transactions_awaiting_ai, :transactions_modified, :status)
    assert_includes rule_run.error_message.to_s, "no_family_consent"
    assert_equal 0, Ai::GenerationRun.count
  end

  private
    def detect(family, transaction_ids)
      Ai::GenerationJob.perform_now(:detect_merchants, ai_run_args(:detect_merchants, ids: transaction_ids, family: family))
    end
end
