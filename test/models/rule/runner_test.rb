require "test_helper"

class Rule::RunnerTest < ActiveSupport::TestCase
  include EntriesTestHelper, ActiveJob::TestHelper, AiRuleScopeTestHelper

  setup do
    use_ai_routes
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Runner test", balance: 1000, currency: "USD", accountable: Depository.new)
    @groceries = @family.categories.create!(name: "Groceries")
    @dining = @family.categories.create!(name: "Dining")
    @tag_a = @family.tags.create!(name: "Tag A")
    @tag_b = @family.tags.create!(name: "Tag B")

    @whole_foods = create_transaction(account: @account, name: "Whole Foods Market").transaction
    @other = create_transaction(account: @account, name: "Hardware store").transaction
  end

  test "the rule higher up wins when two rules set the same field" do
    create_rule("Top", "Whole Foods", category: @groceries)
    create_rule("Bottom", "Whole Foods", category: @dining)

    run_active_rules

    assert_equal @groceries, @whole_foods.reload.category
  end

  test "reordering changes which rule wins" do
    top = create_rule("Top", "Whole Foods", category: @groceries)
    bottom = create_rule("Bottom", "Whole Foods", category: @dining)
    Rule::Layout.new(@family).reorder!([ "rule:#{bottom.id}", "rule:#{top.id}" ])

    run_active_rules

    assert_equal @dining, @whole_foods.reload.category
  end

  test "rules in a group run where the group stands in the list" do
    create_rule("Loose", "Whole Foods", category: @groceries)
    grouped = create_rule("Grouped", "Whole Foods", category: @dining)
    group = @family.rule_groups.create!(name: "Dining")
    grouped.update!(rule_group: group)

    run_active_rules
    assert_equal @groceries, @whole_foods.reload.category

    @whole_foods.update!(category: nil)
    loose_key = "rule:#{@family.rules.find_by!(name: "Loose").id}"
    Rule::Layout.new(@family).reorder!([ "group:#{group.id}", loose_key ])

    run_active_rules
    assert_equal @dining, @whole_foods.reload.category
  end

  test "a rule higher up claims the field even when it changes nothing" do
    @whole_foods.update!(category: @groceries)
    create_rule("Top", "Whole Foods", category: @groceries)
    create_rule("Bottom", "Whole Foods", category: @dining)

    run_active_rules

    assert_equal @groceries, @whole_foods.reload.category
  end

  test "rules further down still set fields the rules above leave alone" do
    create_rule("Top", "Whole Foods", category: @groceries)
    create_rule("Bottom", "Whole", name: "Whole Foods")

    run_active_rules

    @whole_foods.reload
    assert_equal @groceries, @whole_foods.category
    assert_equal "Whole Foods", @whole_foods.entry.name
  end

  test "a rule above whose category was deleted does not claim the field" do
    deleted = @family.categories.create!(name: "Deleted")
    create_rule("Top", "Whole Foods", category: deleted)
    create_rule("Bottom", "Whole Foods", category: @dining)
    deleted.destroy!

    run_active_rules

    assert_equal @dining, @whole_foods.reload.category
  end

  test "a rule above with a blank name does not claim the name" do
    top = create_rule("Top", "Whole Foods", name: "Placeholder")
    top.actions.first.update_column(:value, "")
    create_rule("Bottom", "Whole", name: "Whole Foods")

    run_active_rules

    assert_equal "Whole Foods", @whole_foods.reload.entry.name
  end

  test "stop processing keeps rules further down away from matched transactions" do
    create_rule("Top", "Whole Foods", category: @groceries, stop_processing: true)
    create_rule("Bottom", "o", name: "Renamed")

    run_active_rules

    assert_equal "Whole Foods Market", @whole_foods.reload.entry.name
    assert_equal "Renamed", @other.reload.entry.name
  end

  test "tags from several rules add up" do
    create_rule("Top", "Whole Foods", tags: [ @tag_a ])
    create_rule("Bottom", "Whole Foods", tags: [ @tag_b ])

    run_active_rules

    assert_equal [ @tag_a, @tag_b ].map(&:id).sort, @whole_foods.reload.tag_ids.sort
  end

  test "locked fields stay unchanged in the scheduled run" do
    @whole_foods.update!(category: @dining)
    @whole_foods.lock_attr!(:category_id)
    create_rule("Top", "Whole Foods", category: @groceries)

    run_active_rules

    assert_equal @dining, @whole_foods.reload.category
  end

  test "applying a single rule runs the active rules above it first" do
    top = create_rule("Top", "Whole Foods", category: @groceries)
    bottom = create_rule("Bottom", "Whole Foods", category: @dining)

    runs = Rule::Runner.new(@family, rules: [ bottom ], execution_type: "manual").run

    # Same as the full run: the top rule sets the category and wins
    assert_equal @groceries, @whole_foods.reload.category
    assert_equal [ top, bottom ], runs.map(&:rule)
  end

  test "applying a single rule does not run the rules below it" do
    top = create_rule("Top", "Whole Foods", category: @groceries)
    create_rule("Bottom", "Hardware", category: @dining)

    Rule::Runner.new(@family, rules: [ top ], execution_type: "manual").run

    assert_equal @groceries, @whole_foods.reload.category
    assert_nil @other.reload.category
  end

  test "ignoring locks only applies to the applied rule, not the rules above" do
    @whole_foods.entry.lock_attr!(:name)
    create_rule("Top", "Whole Foods", name: "Renamed")
    bottom = create_rule("Bottom", "Whole Foods", category: @dining)

    Rule::Runner.new(@family, rules: [ bottom ], execution_type: "manual", ignore_attribute_locks: true).run

    @whole_foods.reload
    assert_equal "Whole Foods Market", @whole_foods.entry.name
    assert_equal @dining, @whole_foods.category
  end

  test "applying a single rule respects stop processing above it" do
    create_rule("Top", "Whole Foods", category: @groceries, stop_processing: true)
    bottom = create_rule("Bottom", "Whole Foods", name: "Renamed")

    Rule::Runner.new(@family, rules: [ bottom ], execution_type: "manual").run

    assert_equal "Whole Foods Market", @whole_foods.reload.entry.name
  end

  test "inactive rules above do not claim fields" do
    create_rule("Top", "Whole Foods", category: @groceries, active: false)
    bottom = create_rule("Bottom", "Whole Foods", category: @dining)

    Rule::Runner.new(@family, rules: [ bottom ], execution_type: "manual").run

    assert_equal @dining, @whole_foods.reload.category
  end

  test "an AI action above does not keep rules below from setting the field" do
    @family.rules.create!(
      name: "AI",
      resource_type: "transaction",
      active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "auto_categorize") ]
    )
    bottom = create_rule("Bottom", "Whole Foods", category: @dining)

    Rule::Runner.new(@family, rules: [ bottom ], execution_type: "manual").run

    assert_equal @dining, @whole_foods.reload.category
  end

  test "an AI job that finishes before the runner records the run still finishes it" do
    use_ai_routes
    stub_ai(:categorize, returns: { categorizations: [ { transaction_id: @whole_foods.id, category_name: @groceries.name } ] })
    rule = ai_rule("AI", "Whole Foods", "auto_categorize")

    runs = perform_enqueued_jobs(only: Ai::GenerationJob) { Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run }

    assert_equal [ "success", 0, 0 ], runs.last.reload.values_at(:status, :pending_jobs_count, :transactions_awaiting_ai)
    assert runs.last.finished?
  end

  test "a rule's first AI job finishing before its second action queues doesn't finish the run" do
    use_ai_routes
    rule = ai_rule("AI", "Whole Foods", "auto_categorize", "auto_detect_merchants")
    seen = []
    Ai::GenerationJob.any_instance.stubs(:enqueue).with do |*|
      run = RuleRun.last
      run.complete_job! if seen.empty?   # the first job is done before the second action counts its own
      seen << run.reload.values_at(:status, :pending_jobs_count)
      true
    end.returns(true)

    run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.last.reload

    assert_equal [ "pending", 1 ], seen.first, "the second action counted its job before the first was queued"
    assert_equal [ "pending", 1 ], run.values_at(:status, :pending_jobs_count), "the second job is still out"
    assert_not run.finished?

    run.complete_job!
    assert_equal "success", run.reload.status
  end

  test "an AI job the queue refuses stays counted, and the run waits for its delivery" do
    use_ai_routes
    rule = ai_rule("AI", "Whole Foods", "auto_categorize", "auto_detect_merchants")
    Ai::GenerationJob.any_instance.stubs(:enqueue).returns(true).then.returns(false)

    run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.last.reload

    assert_equal [ "pending", 2, 2 ], run.values_at(:status, :pending_jobs_count, :transactions_awaiting_ai)
    assert_equal 2, Ai::GenerationRun.count
  end

  test "an action that raises after an AI action still queues the AI job the rule counted" do
    use_ai_routes
    rule = ai_rule("AI", "Whole Foods", "auto_categorize")
    rule.actions.create!(action_type: "set_transaction_category", value: @groceries.id)
    Rule::ActionExecutor::SetTransactionCategory.any_instance.stubs(:execute).raises(StandardError, "boom")

    run = nil
    assert_enqueued_jobs 1, only: Ai::GenerationJob do
      run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.last.reload
    end

    assert_equal [ "failed", 1, 1 ], run.values_at(:status, :pending_jobs_count, :transactions_awaiting_ai)
  end

  test "when one of a rule's AI runs can't be saved, none is counted or queued" do
    use_ai_routes
    rule = ai_rule("AI", "Whole Foods", "auto_categorize", "auto_detect_merchants")
    Family.any_instance.stubs(:auto_detect_transaction_merchants_later).raises(ActiveRecord::StatementInvalid, "connection lost")

    run = nil
    assert_no_enqueued_jobs only: Ai::GenerationJob do
      run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.last.reload
    end

    assert_equal [ "failed", 0, 0 ], run.values_at(:status, :pending_jobs_count, :transactions_awaiting_ai)
    assert run.finished?
    assert_equal 0, Ai::GenerationRun.count
  end

  test "a mixed rule whose AI job the queue refuses counts what its other actions changed, and waits for delivery" do
    use_ai_routes
    rule = create_rule("Mixed", "o", tags: [ @tag_a ])
    rule.actions.create!(action_type: "auto_categorize")
    Ai::GenerationJob.any_instance.stubs(:enqueue).returns(false)

    runner = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual")
    run = runner.run.first.reload

    assert_equal [ @tag_a ], @other.reload.tags
    assert_equal [ "pending", 2, 2, 1 ], run.values_at(:status, :transactions_processed, :transactions_modified, :pending_jobs_count)
    assert_nil run.error_message
    assert Ai::GenerationRun.sole.next_job, "the job is saved for Ai::GenerationDeliveryJob"
    assert_equal 2, runner.changed_now_count
  end

  test "an action that raises keeps the changes of the actions before it in the run" do
    rule = create_rule("Two actions", "o", tags: [ @tag_a ], category: @groceries)
    Rule::ActionExecutor::SetTransactionTags.any_instance.stubs(:execute).raises(StandardError, "boom")

    runner = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual")
    run = runner.run.first.reload

    assert_equal [ "failed", 2, "StandardError: boom" ], run.values_at(:status, :transactions_modified, :error_message)
    assert_equal 2, runner.changed_now_count
    assert_equal [ "boom" ], runner.errors.map(&:message)
  end

  test "a rule above that cannot be matched does not stop the applied rule" do
    broken = create_rule("Broken", "Whole Foods", category: @groceries)
    broken.conditions.first.update!(condition_type: "transaction_notes")
    Rule::ConditionFilter::TransactionNotes.any_instance.stubs(:apply).raises(ActiveRecord::StatementInvalid, "bad condition")
    bottom = create_rule("Bottom", "Whole Foods", category: @dining)

    Rule::Runner.new(@family, rules: [ bottom ], execution_type: "manual").run

    assert_equal @dining, @whole_foods.reload.category
  end

  test "the effective date still limits which transactions a rule touches" do
    old = create_transaction(account: @account, name: "Whole Foods old", date: 2.years.ago.to_date).transaction
    create_rule("Top", "Whole Foods", category: @groceries, effective_date: 1.year.ago.to_date)

    run_active_rules

    assert_equal @groceries, @whole_foods.reload.category
    assert_nil old.reload.category
  end

  test "records a rule run per executed rule with the scheduled type" do
    top = create_rule("Top", "Whole Foods", category: @groceries, stop_processing: true)
    bottom = create_rule("Bottom", "o", name: "Renamed")

    runs = run_active_rules

    assert_equal [ top, bottom ], runs.map(&:rule)
    assert_equal %w[scheduled scheduled], runs.map(&:execution_type)
    # The bottom rule no longer sees the transaction the top rule stopped
    assert_equal 1, runs.last.transactions_queued
  end

  test "a rule with an AI action ends as a success with nothing changed when AI isn't set up" do
    use_no_ai
    rule = ai_rule("AI", "Whole Foods", "auto_categorize", "auto_detect_merchants")

    run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "scheduled").run.first.reload

    assert_equal "success", run.status
    assert_equal 0, run.transactions_modified
    assert_equal 0, run.pending_jobs_count
  end

  test "a rule with an AI action records its other actions' changes as modified" do
    Family.any_instance.stubs(:auto_categorize_transactions_later).returns(true)
    @whole_foods.tags << @tag_a
    rule = create_rule("Mixed", "o", tags: [ @tag_a ])
    rule.actions.create!(action_type: "auto_categorize")

    runner = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual")
    # The AI action counted its job in the database (RuleRun#await_ai!).
    run = runner.run.first.reload

    # Whole Foods already carries the tag, so only the other match changes now.
    assert_equal 1, runner.changed_now_count
    assert_equal "pending", run.status
    assert_equal 2, run.transactions_queued
    assert_equal 2, run.transactions_processed
    assert_equal 1, run.transactions_modified

    assert_equal 0, run.transactions_blocked

    # The job changed both matches, including the one just tagged.
    run.ai_handled!(handled: 2, modified_ids: [ @whole_foods.id, @other.id ])
    run.complete_job!

    assert_equal "success", run.reload.status
    assert_equal 2, run.transactions_modified
    assert_equal 1, run.job_transactions_modified
    assert_equal 0, run.transactions_blocked
  end

  test "an AI job that reports before the run records its own changes keeps them" do
    extra = [ "Coffee shop", "Bookstore", "Toy outlet" ].map { |name| create_transaction(account: @account, name: name).transaction }
    # Report before the runner writes its own count. Both the tag action and
    # the AI job change the hardware store transaction, and neither changes Coffee shop.
    Family.any_instance.stubs(:auto_categorize_transactions_later).with do |_transactions, rule_run_id:, **|
      RuleRun.find(rule_run_id).ai_handled!(handled: 5, modified_ids: [ @whole_foods.id, @other.id, extra.second.id ])
      true
    end.returns(true)
    [ @whole_foods, extra.first, extra.second ].each { |transaction| transaction.tags << @tag_a }
    rule = create_rule("Mixed", "o", tags: [ @tag_a ])
    rule.actions.create!(action_type: "auto_categorize")

    run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.first   # as returned, not reloaded

    assert_equal 5, run.transactions_queued
    assert_equal 2, run.job_transactions_modified
    assert_equal 4, run.transactions_modified
  end

  test "a rule with only an AI action records nothing modified until its job reports" do
    Family.any_instance.stubs(:auto_categorize_transactions_later).returns(true)
    rule = @family.rules.create!(
      name: "AI only",
      resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "o") ],
      actions: [ Rule::Action.new(action_type: "auto_categorize") ]
    )

    runner = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual")
    run = runner.run.first

    assert_equal 0, runner.changed_now_count
    assert_equal "pending", run.status
    assert_equal 2, run.transactions_processed
    assert_equal 0, run.transactions_modified
  end

  test "a rule with only an AI action counts a locked match as processed" do
    handed_to_ai = []
    Family.any_instance.stubs(:auto_categorize_transactions_later).with do |transactions, rule_run_id:, **|
      handed_to_ai.concat(transactions.pluck(:id))
      true
    end.returns(true)
    @whole_foods.lock_attr!(:category_id)
    rule = @family.rules.create!(
      name: "AI only",
      resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "o") ],
      actions: [ Rule::Action.new(action_type: "auto_categorize") ]
    )

    run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.first

    # The lock keeps Whole Foods from the AI, yet the run still processed it.
    assert_equal [ @other.id ], handed_to_ai
    assert_equal 2, run.transactions_queued
    assert_equal 2, run.transactions_processed
  end

  test "a rule without an AI action records processed and modified as before" do
    @whole_foods.tags << @tag_a
    rule = create_rule("Tags", "o", tags: [ @tag_a ])

    run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.first

    assert_equal "success", run.status
    assert_equal 2, run.transactions_processed
    assert_equal 1, run.transactions_modified
  end

  test "a run never records more modified than it matched" do
    rule = create_rule("Two actions", "o", category: @groceries, tags: [ @tag_a ])

    runner = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual")
    run = runner.run.first

    assert_equal 2, run.transactions_queued
    assert_equal 2, run.transactions_modified
    assert_equal 2, runner.changed_now_count
  end

  test "a run with an AI action never records more modified than it matched" do
    Family.any_instance.stubs(:auto_categorize_transactions_later).returns(true)
    rule = create_rule("Two actions and AI", "o", name: "Renamed", tags: [ @tag_a ])
    rule.actions.create!(action_type: "auto_categorize")

    run = Rule::Runner.new(@family, rules: [ rule ], execution_type: "manual").run.first.reload

    assert_equal "pending", run.status
    assert_equal 2, run.transactions_modified
  end

  test "a failing rule is recorded and the remaining rules still run" do
    top = create_rule("Top", "Whole Foods", category: @groceries)
    create_rule("Bottom", "Hardware", name: "Renamed")
    Rule::ActionExecutor::SetTransactionCategory.any_instance.stubs(:execute).raises(StandardError, "boom")

    runner = Rule::Runner.new(@family, rules: @family.rules, execution_type: "manual")
    runs = runner.run

    assert_equal "failed", runs.first.status
    assert runs.first.reload.finished?
    assert_equal top, runs.first.rule
    assert_equal "Renamed", @other.reload.entry.name
    assert_equal [ "boom" ], runner.errors.map(&:message)
  end

  test "every action of a rule works on the transactions it matched" do
    @family.rules.create!(
      name: "Rename and categorize",
      resource_type: "transaction",
      active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      # The rename runs first and changes the name the condition reads
      actions: [
        Rule::Action.new(action_type: "set_transaction_name", value: "Groceries store"),
        Rule::Action.new(action_type: "set_transaction_category", value: @groceries.id)
      ]
    )
    create_rule("Catch-all", "o", category: @dining)

    run_active_rules

    @whole_foods.reload
    assert_equal "Groceries store", @whole_foods.entry.name
    assert_equal @groceries, @whole_foods.category
    assert_equal @dining, @other.reload.category
  end

  test "applying a single rule sees the changes the rules above make" do
    create_rule("Rename", "Whole Foods", name: "Supermarket")
    middle = create_rule("Middle", "Supermarket", category: @groceries)
    create_rule("Catch-all", "o", category: @dining)

    Rule::Runner.new(@family, rules: [ middle ], execution_type: "manual").run

    @whole_foods.reload
    single_result = [ @whole_foods.entry.name, @whole_foods.category ]
    assert_equal [ "Supermarket", @groceries ], single_result
    # The catch-all below the applied rule did not run
    assert_nil @other.reload.category

    run_active_rules

    @whole_foods.reload
    assert_equal single_result, [ @whole_foods.entry.name, @whole_foods.category ]
    assert_equal @dining, @other.reload.category
  end

  test "a rule with a broken action does not stop the rules below" do
    broken = create_rule("Broken", "Whole Foods", category: @groceries)
    broken.actions.first.update_column(:action_type, "unknown_action")
    create_rule("Bottom", "Whole Foods", category: @dining)

    runner = Rule::Runner.new(@family, rules: @family.rules, execution_type: "manual")
    runs = runner.run

    assert_equal [ "failed", "success" ], runs.map(&:status)
    assert_equal @dining, @whole_foods.reload.category
  end

  test "a broken action above an applied rule does not stop it" do
    broken = create_rule("Broken", "Whole Foods", category: @groceries)
    broken.actions.first.update_column(:action_type, "unknown_action")
    bottom = create_rule("Bottom", "Whole Foods", category: @dining)

    Rule::Runner.new(@family, rules: [ bottom ], execution_type: "manual").run

    assert_equal @dining, @whole_foods.reload.category
  end

  test "a split rule higher up keeps the categories it gives the children" do
    split = { splits: [
      { type: "percentage", name: "Whole Foods groceries", share: "50", category_id: @groceries.id },
      { type: "percentage", name: "Whole Foods other", share: "50" }
    ] }
    @family.rules.create!(
      name: "Split", resource_type: "transaction", active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "split_transaction", value: split.to_json) ]
    )
    create_rule("Bottom", "Whole Foods", category: @dining)

    run_active_rules

    children = @whole_foods.entry.reload.child_entries.index_by(&:name)
    assert_equal @groceries, children["Whole Foods groceries"].transaction.category
    # The split set no category here, so the rule below still may.
    assert_equal @dining, children["Whole Foods other"].transaction.category
  end

  test "a category rule looks its category up once, not again for its claims" do
    5.times { |i| create_rule("Rule #{i}", "Whole Foods", category: i.even? ? @groceries : @dining) }

    category_queries = []
    callback = ->(*, payload) { category_queries << payload[:sql] if payload[:sql].include?('FROM "categories"') }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { run_active_rules }

    assert_equal @groceries, @whole_foods.reload.category
    assert_operator category_queries.size, :<=, 5, category_queries.join("\n")
  end

  test "raises LockBusy while another run holds the family lock" do
    create_rule("Top", "Whole Foods", category: @groceries)

    # Transactional tests share one PG session, and a session can re-take its
    # own advisory lock, so holding it needs a separate connection.
    config = ActiveRecord::Base.connection_pool.db_config.configuration_hash
    other = PG.connect({
      dbname: config[:database], host: config[:host], port: config[:port],
      user: config[:username] || config[:user], password: config[:password]
    }.compact)
    other.exec("SELECT pg_advisory_lock(#{Rule::Runner.advisory_lock_key(@family.id)})")

    assert_raises(Rule::Runner::LockBusy) { run_active_rules }
    assert_nil @whole_foods.reload.category
  ensure
    other&.close
  end

  test "the rule higher up wins the notes field" do
    create_rule("Top", "Whole Foods", notes: "Groceries run")
    create_rule("Bottom", "Whole Foods", append_notes: "Check receipt")

    run_active_rules

    assert_equal "Groceries run", @whole_foods.reload.entry.notes
  end

  test "lines from several appending rules add up" do
    create_rule("Top", "Whole Foods", append_notes: "Check receipt")
    create_rule("Bottom", "Whole", append_notes: "Reimbursable")

    run_active_rules
    run_active_rules

    assert_equal "Check receipt\nReimbursable", @whole_foods.reload.entry.notes
  end

  test "a blank note action above does not claim the notes" do
    top = create_rule("Top", "Whole Foods", notes: "Placeholder")
    top.actions.first.update_column(:value, " ")
    blank_append = create_rule("Middle", "Whole Foods", append_notes: "Placeholder")
    blank_append.actions.first.update_column(:value, "\n")
    create_rule("Bottom", "Whole", notes: "Groceries run")

    run_active_rules

    assert_equal "Groceries run", @whole_foods.reload.entry.notes
  end

  test "an appended note keeps a rule further down from replacing the notes" do
    create_rule("Top", "Whole Foods", append_notes: "Check receipt")
    create_rule("Bottom", "Whole Foods", notes: "Groceries run")

    run_active_rules
    run_active_rules

    assert_equal "Check receipt", @whole_foods.reload.entry.notes
  end

  # An AI action hands the transactions to the provider and locks the field it fills, so in a run a
  # person started it only takes the accounts that person may categorize (Rule::AiEnrichment).
  test "AI actions take only the accounts the member running the rule may categorize" do
    probes = ai_scope_probes

    run_ai_rule("auto_categorize", user: users(:family_member))

    assert_equal probes.values_at(:shared, :member_private).sort, ai_batch_ids
  end

  test "AI actions run by an admin leave out a member's account not shared with them" do
    probes = ai_scope_probes

    run_ai_rule("auto_categorize", user: users(:family_admin))

    assert_equal probes.values_at(:shared, :read_only, :admin_private).sort, ai_batch_ids
  end

  # As the note under Recent Runs says: what an AI action leaves out counts as processed, not modified.
  test "matches on accounts the member can't categorize count as processed" do
    ai_scope_probes

    run = run_ai_rule("auto_categorize", user: users(:family_member)).sole

    assert_equal [ 4, 4 ], [ run.transactions_queued, run.transactions_processed ]
    assert_equal 2, run.transactions_awaiting_ai
  end

  test "merchant detection takes the same accounts as AI categorization" do
    probes = ai_scope_probes

    run_ai_rule("auto_detect_merchants", user: users(:family_member))

    assert_equal probes.values_at(:shared, :member_private).sort, ai_batch_ids(:detect_merchants)
  end

  test "AI actions in a run nobody started take every matched account" do
    probes = ai_scope_probes

    run_ai_rule("auto_categorize", user: nil, execution_type: "scheduled")

    assert_equal probes.values.sort, ai_batch_ids
  end

  test "AI actions take nothing when the member who started the run is gone, and the other actions still run" do
    probes = ai_scope_probes
    family = families(:dylan_family)
    category = family.categories.create!(name: "AI scope category")
    rule = ai_scope_rule
    rule.actions.create!(action_type: "set_transaction_category", value: category.id)

    Rule::Runner.new(family, rules: [ rule ], execution_type: "manual", user_id: SecureRandom.uuid).run

    assert_empty ai_batch_ids
    assert_equal probes.values.sort, Transaction.where(category: category).pluck(:id).sort
  end

  test "AI actions leave the other actions of the rule on every matched account" do
    probes = ai_scope_probes
    family = families(:dylan_family)
    category = family.categories.create!(name: "AI scope category")
    rule = ai_scope_rule
    rule.actions.create!(action_type: "set_transaction_category", value: category.id)

    Rule::Runner.new(family, rules: [ rule ], execution_type: "manual", user_id: users(:family_member).id).run

    assert_equal probes.values.sort, Transaction.where(category: category).pluck(:id).sort
  end

  test "an AI job leaves out an account whose share was revoked after the rule queued it" do
    probes = ai_scope_probes
    families(:dylan_family).categories.create!(name: "AI scope category")
    run_ai_rule("auto_categorize", user: users(:family_member))
    account_shares(:depository_shared_with_member).destroy!
    requests = stub_ai(:categorize, returns: { categorizations: [] })

    perform_enqueued_jobs(only: Ai::GenerationJob)

    sent = requests.flat_map { _1.schema.dig(:properties, :categorizations, :items, :properties, :transaction_id, :enum) }
    assert_equal [ probes[:member_private] ], sent
  end

  test "a fallback route doesn't get an account whose share was revoked after the first route failed" do
    probes = ai_scope_probes
    category = families(:dylan_family).categories.create!(name: "AI scope category")
    run_ai_rule("auto_categorize", user: users(:family_member))
    use_ai_routes(categorize: %w[gpu/qwen3-8b openai/gpt-4.1-mini])
    sent = []
    stub_ai(:categorize) do |request|
      ids = request.schema.dig(:properties, :categorizations, :items, :properties, :transaction_id, :enum)
      sent << [ request.model.endpoint.name, ids.sort ]
      next { categorizations: ids.map { { transaction_id: _1, category_name: category.name } } } unless request.model.endpoint.name == "gpu"

      account_shares(:depository_shared_with_member).destroy!
      raise Ai::Error::Timeout, "timed out"
    end

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_equal [ [ "gpu", probes.values_at(:shared, :member_private).sort ], [ "openai", [ probes[:member_private] ] ] ], sent
    assert_equal [ probes[:member_private] ], Transaction.where(category:).pluck(:id)
    assert_equal 0, RuleRun.last.transactions_awaiting_ai
  end

  test "a request sent again re-reads the shares, not the query cache, when another process revoked one meanwhile" do
    probes = ai_scope_probes
    category = families(:dylan_family).categories.create!(name: "AI scope category")
    run_ai_rule("auto_categorize", user: users(:family_member))
    share = account_shares(:depository_shared_with_member)
    sent = []
    stub_ai(:categorize) do |request|
      ids = request.schema.dig(:properties, :categorizations, :items, :properties, :transaction_id, :enum)
      sent << ids.sort
      next { categorizations: ids.map { { transaction_id: _1, category_name: category.name } } } if sent.size > 1

      # Through the raw connection, as another process would: Active Record's own writes clear its query cache.
      AccountShare.connection.raw_connection.exec_params("DELETE FROM account_shares WHERE id = $1", [ share.id ])
      raise Ai::Error::Preempted, "an interactive request needed the model host"
    end
    retry_stubbed_requests!

    ActiveRecord::Base.cache { perform_enqueued_jobs(only: Ai::GenerationJob) }

    assert_equal [ probes.values_at(:shared, :member_private).sort, [ probes[:member_private] ] ], sent
  end

  test "a shadow run doesn't count against the model an account whose share was revoked as its request was sent" do
    probes = ai_scope_probes
    family = families(:dylan_family)
    family.update!(categorization_shadow_rate: 1.0)
    category = family.categories.create!(name: "AI scope category")
    shadow_requests = 0
    stub_ai do |request|
      unless request.is_a?(Ai::Transport::Base::JudgeRequest)
        next { categorizations: probes.values.map { { transaction_id: _1, category_name: category.name } } }
      end

      if (shadow_requests += 1) == 1
        account_shares(:depository_shared_with_member).destroy!
        raise Ai::Error::Preempted, "an interactive request needed the model host"
      end
      request.states.transform_values { { category: [ category.name, 0.9 ] } }
    end
    retry_stubbed_requests!

    with_env_overrides(CATEGORIZATION_SHADOW_RATE: nil) do
      run_ai_rule("auto_categorize", user: users(:family_member))
      perform_enqueued_jobs(only: Ai::GenerationJob)
      perform_enqueued_jobs(only: Ai::ShadowJob)
    end

    assert_equal [ [ probes[:member_private], true ] ], Ai::Comparison.where(family:).pluck(:subject_id, :agreed)
  end

  test "a shadow run leaves out an account whose share was revoked after the primary ran" do
    probes = ai_scope_probes
    family = families(:dylan_family)
    family.update!(categorization_shadow_rate: 1.0)
    category = family.categories.create!(name: "AI scope category")
    requests = stub_ai do |request|
      next request.states.transform_values { { category: [ category.name, 0.9 ] } } if request.is_a?(Ai::Transport::Base::JudgeRequest)

      { categorizations: probes.values.map { { transaction_id: _1, category_name: category.name } } }
    end

    with_env_overrides(CATEGORIZATION_SHADOW_RATE: nil) do
      run_ai_rule("auto_categorize", user: users(:family_member))
      perform_enqueued_jobs(only: Ai::GenerationJob)
      account_shares(:depository_shared_with_member).destroy!
      perform_enqueued_jobs(only: Ai::ShadowJob)
    end

    shadow = requests.select { _1.feature == :shadow_categorize }.sole
    assert_equal [ probes[:member_private] ], shadow.states.keys.map(&:to_s)
  end

  private
    def ai_rule(name, match, *action_types)
      @family.rules.create!(
        name:, resource_type: "transaction", active: true,
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: match) ],
        actions: action_types.map { Rule::Action.new(action_type: _1) }
      )
    end

    def run_ai_rule(action_type, user:, execution_type: "manual")
      Rule::Runner.new(families(:dylan_family), rules: [ ai_scope_rule(action_type) ], execution_type:, user_id: user&.id).run
    end

    def run_active_rules
      Rule::Runner.new(@family, rules: @family.rules.where(active: true), execution_type: "scheduled").run
    end

    def create_rule(name, match, category: nil, tags: nil, stop_processing: false, active: true, effective_date: nil, **options)
      actions = []
      actions << Rule::Action.new(action_type: "set_transaction_category", value: category.id) if category
      actions << Rule::Action.new(action_type: "set_transaction_tags", value: tags.map(&:id)) if tags
      actions << Rule::Action.new(action_type: "set_transaction_name", value: options[:name]) if options[:name]
      actions << Rule::Action.new(action_type: "set_transaction_notes", value: options[:notes]) if options[:notes]
      actions << Rule::Action.new(action_type: "append_transaction_notes", value: options[:append_notes]) if options[:append_notes]

      @family.rules.create!(
        name: name,
        resource_type: "transaction",
        active: active,
        stop_processing: stop_processing,
        effective_date: effective_date,
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: match) ],
        actions: actions
      )
    end
end
