require "test_helper"

class RecurringTransaction::SuggestionTest < ActiveSupport::TestCase
  ai_capsule!
  include ActiveJob::TestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @family.recurring_transactions.destroy_all
    @entry = create_entry(name: "GYM MEMBERSHIP", amount: 40, date: Date.current)
    use_ai_routes
  end

  test "the job rechecks consent and fails with the router's reason" do
    stub_ai(:bill_setup, returns: raw(name: "Gym"))
    suggestion = fill_suggestion
    use_no_ai

    run_job(suggestion)

    assert suggestion.failed?
    assert_equal "not_configured", suggestion.error
  end

  test "a suggestion keeps the model and endpoint that answered" do
    use_ai_routes(bill_setup: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    stub_ai(:bill_setup, returns: raw(name: "Gym"))

    assert_equal [ "qwen3-8b", "gpu", nil ], served_by(run_job(fill_suggestion))
  end

  { "is down" => Ai::Error::Unreachable, "gave an unusable answer" => Ai::Error::InvalidOutput }.each do |reason, error|
    test "a suggestion another model answered keeps the one that #{reason}" do
      use_ai_routes(bill_setup: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
      asked = []
      stub_ai(:bill_setup) do |request|
        asked << request.model.name
        request.model.name == "qwen3-8b" ? raise(error, "no answer") : raw(name: "Gym")
      end

      suggestion = run_job(fill_suggestion)

      assert suggestion.complete?
      assert_equal %w[qwen3-8b gpt-4.1-mini], asked.uniq
      assert_equal [ "gpt-4.1-mini", "openai", "qwen3-8b · gpu" ], served_by(suggestion)
    end
  end

  test "a provider failure leaves a safe code and logs the detail" do
    stub_ai(:bill_setup, raises: Ai::Error::InvalidOutput.new("IBAN DE89 3704 0044 0532 0130 00"))
    suggestion = fill_suggestion

    run_job(suggestion)

    assert suggestion.failed?
    assert_equal "generation_failed", suggestion.error
    entry = DebugLogEntry.where(category: "bill_setup").last
    assert_equal "IBAN #{Ai::Instrumentation::Redactor::MASK}", entry.metadata["error_message"]
    assert_equal suggestion.id, entry.metadata["suggestion_id"]
  end

  test "a revoked entry share stops evidence gathering before the provider call" do
    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    suggestion = @family.recurring_transaction_suggestions.create!(user: member, entry: @entry, mode: :fill)
    requests = stub_ai(:bill_setup, returns: raw(name: "Should not appear"))
    account_shares(:depository_shared_with_member).destroy!

    run_job(suggestion)

    assert_empty requests
    assert suggestion.reload.failed?
    assert_equal "generation_failed", suggestion.error
  end

  test "a revoked bill share stops evidence gathering before the provider call" do
    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    series = create_series(name: "Gym")
    create_entry(name: "Gym", amount: 40, date: Date.current.beginning_of_month + 8.days - 1.month)
    suggestion = @family.recurring_transaction_suggestions.create!(
      user: member, recurring_transaction: series, mode: :configure
    )
    requests = stub_ai(:bill_setup, returns: raw(name: "Should not appear"))
    account_shares(:depository_shared_with_member).destroy!

    run_job(suggestion)

    assert_empty requests
    assert suggestion.reload.failed?
  end

  test "the result is broadcast only after the surrounding transaction commits" do
    stub_provider(raw(name: "Gym"))
    suggestion = fill_suggestion
    answer = suggestion.ai_generation.call
    Turbo::StreamsChannel.expects(:broadcast_replace_to).never

    ActiveRecord::Base.transaction do
      suggestion.apply_ai(answer)
      raise ActiveRecord::Rollback
    end

    assert suggestion.reload.pending?
  end

  test "a broadcast failure does not roll the result back" do
    stub_provider(raw(name: "Gym"))
    suggestion = fill_suggestion
    answer = suggestion.ai_generation.call
    Turbo::StreamsChannel.stubs(:broadcast_replace_to).raises(StandardError, "cable down")

    assert_nothing_raised { suggestion.apply_ai(answer) }
    assert suggestion.reload.complete?
  end

  test "only one pending fill suggestion exists per entry and requester" do
    suggestion = fill_suggestion

    assert_raises(ActiveRecord::RecordNotUnique) do
      @family.recurring_transaction_suggestions.create!(user: @user, entry: @entry, mode: :fill)
    end

    suggestion.update!(status: :failed)
    assert_nothing_raised do
      @family.recurring_transaction_suggestions.create!(user: @user, entry: @entry, mode: :fill)
    end
  end

  test "only one pending configure suggestion exists per bill and requester" do
    series = create_series(name: "Gym")
    suggestion = configure_suggestion(series)

    assert_raises(ActiveRecord::RecordNotUnique) do
      @family.recurring_transaction_suggestions.create!(user: @user, recurring_transaction: series, mode: :configure)
    end

    suggestion.update!(status: :cancelled)
    assert_nothing_raised do
      @family.recurring_transaction_suggestions.create!(user: @user, recurring_transaction: series, mode: :configure)
    end
  end

  test "a new suggestion and its generation run commit together" do
    suggestions = @family.recurring_transaction_suggestions
    attributes = { lock: @entry, user: @user, entry: @entry, income: false, mode: :fill }

    Ai::GenerationRun.stubs(:enqueue).raises(Interrupt) # the process dies before the run is written
    assert_raises(Interrupt) { suggestions.find_or_start!(**attributes) }
    assert_not suggestions.exists?(entry: @entry), "no pending row is left without a run"

    Ai::GenerationRun.unstub(:enqueue)
    suggestion = suggestions.find_or_start!(**attributes)
    assert suggestion.pending?
    assert Ai::GenerationRun.where(family: @family, feature: "bill_setup").exists?
    assert_equal suggestion, suggestions.find_or_start!(**attributes), "a second click reuses the row"
    assert_equal 1, Ai::GenerationRun.where(family: @family, feature: "bill_setup").count
  end

  test "only a pending suggestion records an answer or a failure" do
    stub_provider(raw(name: "Too late"))
    stopped = fill_suggestion
    answer = stopped.ai_generation.call
    stopped.update!(status: :cancelled)
    assert_equal 0, stopped.apply_ai(answer)
    stopped.ai_failed(StandardError.new("late failure"))
    stopped.ai_failed(Ai::Error::Cancelled.new("cancelled"))
    assert stopped.reload.cancelled?
    assert_nil stopped.result
    assert_nil stopped.error

    failed = fill_suggestion
    failed.update!(status: :failed, error: "already failed")
    assert_equal 0, failed.apply_ai(answer)
    assert_equal "already failed", failed.reload.error
    assert_nil failed.result

    pending = fill_suggestion
    pending.ai_failed(Ai::Error::Cancelled.new("cancelled"))
    assert pending.reload.pending?
    assert_nil pending.error
  end

  test "the job's one step ends the run, answered or stopped before it starts" do
    requests = stub_provider(raw(name: "Gym"))
    stopped = fill_suggestion.tap { _1.update!(status: :cancelled) }
    answered = fill_suggestion

    [ answered, stopped ].each do |suggestion|
      args = ai_run_args(:bill_setup, ids: [ suggestion.id ], family: @family, id: suggestion.id)
      Ai::GenerationJob.perform_now(:bill_setup, args)

      assert_not Ai::GenerationRun.exists?(args[:run_id])
    end

    assert_no_enqueued_jobs only: Ai::GenerationJob
    assert_equal 1, requests.size
    assert answered.reload.complete?
    assert stopped.reload.cancelled?
  end

  test "the answer is broadcast as a frame pointing at the stored result" do
    stub_provider(raw(name: "Gym"))
    suggestion = fill_suggestion
    answer = suggestion.ai_generation.call
    html = nil
    Turbo::StreamsChannel.expects(:broadcast_replace_to).with do |*args|
      options = args.last
      html = options[:html]
      args.first == suggestion && options[:target] == ActionView::RecordIdentifier.dom_id(suggestion)
    end

    suggestion.apply_ai(answer)

    assert_includes html, "src=\"/recurring_transactions/smart_fills/#{suggestion.id}\""
  end

  test "sends the charges and the family's categories through the bill_setup prompt" do
    requests = stub_ai(:bill_setup, returns: raw(name: "Gym"))

    complete_answer(fill_suggestion)

    assert_includes requests.first.input, "#{Date.current.iso8601} 40.0 GYM MEMBERSHIP"
    assert_includes requests.first.input, "AVAILABLE CATEGORIES: #{@family.categories.pluck(:name).join(", ")}"
    assert_not_includes requests.first.instructions, "A current configuration is provided"
  end

  test "configure mode raises rather than asking the model to guess with no history" do
    series = create_series(name: "Gym")
    stub_ai(:bill_setup, returns: raw(name: "X"))
    suggestion = configure_suggestion(series)

    error = assert_raises(RecurringTransaction::Suggestion::Error) { suggestion.ai_generation }
    assert_equal "No charge history to analyze", error.message
  end

  test "normalizes provider output: presets clamped, ranges enforced" do
    stub_provider(raw(
      name: "Gym", amount: 40.0, frequency: "fortnightly", day_of_month: 45,
      weekday: 9, month_of_year: 0, bill_type: "loan", confidence: 3.5
    ))

    answer = complete_answer(fill_suggestion)

    assert_nil answer.frequency, "an invented cadence must not survive"
    assert_nil answer.day_of_month
    assert_nil answer.weekday
    assert_nil answer.month_of_year
    assert_nil answer.bill_type
    assert_equal 1.0, answer.confidence, "confidence clamps into 0..1"
    assert_equal 40.0, answer.amount.to_f
  end

  test "autopay treats false as a proposal and other values as none" do
    stub_provider(raw(autopay: false))
    answer = complete_answer(fill_suggestion)
    assert_equal false, answer.autopay
    assert answer.any_proposal?

    stub_provider(raw(autopay: "yes"))
    answer = complete_answer(fill_suggestion)
    assert_nil answer.autopay
    assert_not answer.any_proposal?
  end

  test "categories resolve only to this family's own, case-insensitively" do
    category = @family.categories.create!(name: "Utilities", color: "#0000ff")
    stub_provider(raw(category_name: "utilities"))
    answer = complete_answer(fill_suggestion)
    assert_equal category.id, answer.category_id
    assert_equal "Utilities", answer.category_name

    stub_provider(raw(category_name: "Definitely Not A Real Category"))
    answer = complete_answer(fill_suggestion)
    assert_nil answer.category_id
    assert_nil answer.category_name
  end

  test "configure mode sends the series' current configuration" do
    series = create_series(name: "Gym")
    # On the series' expected day: matching_transactions is day-of-month scoped.
    create_entry(name: "Gym", amount: 40, date: Date.current.beginning_of_month + 8.days - 1.month)
    requests = stub_ai(:bill_setup, returns: raw(confidence: 0.9, rationale: "already right"))

    answer = complete_answer(configure_suggestion(series))
    assert_equal "Gym", current_config_sent(requests.first)["name"]
    assert_includes requests.first.instructions, "A current configuration is provided"
    refute answer.any_proposal?, "all-null fields mean the configuration is already right"

    interval = create_series(name: "Water", amount: 60)
    RecurringTransaction::FrequencyPreset.apply(interval, preset: "interval", interval: 2, interval_unit: "monthly",
                                                          day_of_month: 9)
    interval.save!
    create_entry(name: "Water", amount: 60, date: Date.current.beginning_of_month + 8.days - 2.months)
    requests = stub_ai(:bill_setup, returns: raw(confidence: 0.9, rationale: "already right"))

    complete_answer(configure_suggestion(interval))

    assert_equal "custom", current_config_sent(requests.first)["frequency"]
  end

  test "a one-off keeps the source entry's date instead of a monthly guess" do
    stub_provider(raw(name: "Gym", frequency: RecurringTransaction::FrequencyPreset::ONCE))
    suggestion = fill_suggestion
    series = @family.recurring_transactions.new(first_due_on: Date.current.next_month)

    complete_answer(suggestion)
    suggestion.apply_to(series)

    assert_equal @entry.date, series.first_due_on
  end

  private
    def raw(**overrides)
      {
        name: nil, amount: nil, frequency: nil, day_of_month: nil, weekday: nil,
        month_of_year: nil, category_name: nil, bill_type: nil, autopay: nil,
        confidence: nil, rationale: nil
      }.merge(overrides)
    end

    def served_by(suggestion) = suggestion.values_at(:ai_model, :ai_endpoint, :ai_switched_from)

    def stub_provider(suggestion) = stub_ai(:bill_setup, returns: suggestion)

    def fill_suggestion
      @family.recurring_transaction_suggestions.create!(user: @user, entry: @entry, mode: :fill)
    end

    def configure_suggestion(series)
      @family.recurring_transaction_suggestions.create!(user: @user, recurring_transaction: series, mode: :configure)
    end

    # The requester's answer, as the job applies it, without the job's retry policy.
    def complete_answer(suggestion)
      result = suggestion.ai_generation.call
      suggestion.apply_ai(result)
      suggestion.reload.proposal
    end

    def run_job(suggestion)
      perform_enqueued_jobs do
        Ai::GenerationJob.perform_later(:bill_setup, ai_run_args(:bill_setup, ids: [ suggestion.id ],
                                                                 family: @family, id: suggestion.id))
      end
      suggestion.reload
    end

    def current_config_sent(request) = JSON.parse(request.input.split("CURRENT CONFIGURATION:\n").last)

    def create_entry(name:, amount:, date:)
      accounts(:depository).entries.create!(
        date: date, amount: amount, currency: "USD", name: name,
        entryable: Transaction.new
      )
    end

    def create_series(name:, amount: 40)
      @family.recurring_transactions.create!(
        name: name, account: accounts(:depository), amount: amount, currency: "USD",
        expected_day_of_month: 9, anchor_date: Date.current,
        last_occurrence_date: 1.month.ago.to_date, next_expected_date: Date.current,
        status: "active", manual: true
      )
    end
end
