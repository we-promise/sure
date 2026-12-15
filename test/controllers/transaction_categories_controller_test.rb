require "test_helper"

class TransactionCategoriesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @entry = entries(:transaction)
    @transaction = transactions(:one)
  end

  test "changing the category runs rules set to apply immediately" do
    @entry.account.family.rules.create!(
      name: "Immediate", resource_type: "transaction", active: true, apply_immediately: true,
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ]
    )

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: categories(:income).id } } },
      as: :turbo_stream

    assert_enqueued_with(job: ApplyImmediateRulesJob, args: [ @entry.account.family, { transaction_ids: [ @transaction.id ] } ])
  end

  test "picking the category the transaction already has makes it the user's" do
    category = categories(:income)
    @transaction.enrich_attribute(:category_id, category.id, source: "ai")
    @transaction.lock_attr!(:category_id)
    assert_not @transaction.reload.category_set_by_user?

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: category.id } } },
      as: :turbo_stream

    assert @transaction.reload.category_set_by_user?
  end

  test "picking the category another request replaced after this one loaded the transaction is a change" do
    picked = categories(:food_and_drink)
    assert_equal picked, @transaction.category
    replaced = false
    callback = lambda do |*, payload|
      next if replaced || !payload[:sql].match?(/\ASELECT "transactions"\.\* FROM "transactions" WHERE "transactions"\."id"/)

      replaced = true
      Transaction.where(id: @transaction.id).update_all(category_id: categories(:income).id)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      patch transaction_category_url(@entry),
        params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: picked.id } } },
        as: :turbo_stream
    end

    assert replaced
    assert_response :success
    assert_equal picked, @transaction.reload.category
    assert_not_nil picked.reload.last_used_at, "the change should count as a use of the picked category"
  end

  test "a request that names no category claims none" do
    category = categories(:income)
    @transaction.enrich_attribute(:category_id, category.id, source: "ai")
    @transaction.lock_attr!(:category_id)

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id } } },
      as: :turbo_stream

    assert_equal category, @transaction.reload.category
    assert_not @transaction.category_set_by_user?
  end

  test "assigning a category touches its last_used_at" do
    category = categories(:income)
    assert_nil category.last_used_at

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: category.id } } },
      as: :turbo_stream

    assert_not_nil category.reload.last_used_at
  end

  test "clearing a category does not touch any category's last_used_at" do
    category = @transaction.category
    assert_nil category.last_used_at

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: nil } } },
      as: :turbo_stream

    assert_response :success
    assert_nil @transaction.reload.category_id
    assert_nil category.reload.last_used_at
  end

  test "offers a rule prompt when the chosen category's existing rule does not cover this transaction" do
    category = categories(:income)
    @entry.update!(name: "AMZN Mktp UK")
    rule = @entry.account.family.rules.build(name: "Amazon", resource_type: "transaction", active: true)
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "AMAZON.CO.UK")
    rule.actions.build(action_type: "set_transaction_category", value: category.id.to_s)
    rule.save!

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: category.id } } },
      as: :turbo_stream

    assert_response :success
    # The prompt is rendered into the turbo-stream response (flash is cleared once rendered).
    assert_match %r{/rules/new\?[^"]*action_value=#{category.id}}, response.body
    assert_match %r{/rules/new\?[^"]*name=AMZN\+Mktp\+UK}, response.body
  end

  test "does not offer a rule prompt when an existing rule already covers this transaction" do
    category = categories(:income)
    @entry.update!(name: "AMZN Mktp UK")
    rule = @entry.account.family.rules.build(name: "Amazon", resource_type: "transaction", active: true)
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "AMZN")
    rule.actions.build(action_type: "set_transaction_category", value: category.id.to_s)
    rule.save!

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: category.id } } },
      as: :turbo_stream

    assert_response :success
    assert_not_includes response.body, "action_type=set_transaction_category"
  end

  test "does not offer guests to create a rule they cannot save" do
    category = categories(:income)
    @entry.update!(name: "AMZN Mktp UK")
    rule = @entry.account.family.rules.build(name: "Amazon", resource_type: "transaction", active: true)
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "AMAZON.CO.UK")
    rule.actions.build(action_type: "set_transaction_category", value: category.id.to_s)
    rule.save!
    @entry.account.update!(owner: family_guest)
    sign_in family_guest

    patch transaction_category_url(@entry),
      params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: @transaction.id, category_id: category.id } } },
      as: :turbo_stream

    assert_response :success
    assert_equal category.id, @transaction.reload.category_id
    assert_not_includes response.body, "action_type=set_transaction_category"
  end

  test "a matched transfer's inflow leg does not take a category" do
    outflow, inflow = create_contribution_transfer
    category = categories(:income)

    patch transaction_category_url(inflow.entry),
          params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: inflow.id, category_id: category.id } } },
          as: :turbo_stream

    assert_response :unprocessable_entity
    assert_nil inflow.reload.category_id
    assert_nil outflow.reload.category_id
  end

  test "a matched transfer's outflow leg still takes a category" do
    outflow, _inflow = create_contribution_transfer
    category = categories(:income)

    patch transaction_category_url(outflow.entry),
          params: { entry: { entryable_type: "Transaction", entryable_attributes: { id: outflow.id, category_id: category.id } } },
          as: :turbo_stream

    assert_response :success
    assert_equal category, outflow.reload.category
  end

  private
    def create_contribution_transfer
      outflow = Transaction.create!(kind: "investment_contribution")
      Entry.create!(account: accounts(:depository), entryable: outflow, name: "Contribution", amount: 500, currency: "USD", date: Date.current)
      inflow = Transaction.create!(kind: "funds_movement")
      Entry.create!(account: accounts(:investment), entryable: inflow, name: "Contribution", amount: -500, currency: "USD", date: Date.current)
      Transfer.create!(inflow_transaction: inflow, outflow_transaction: outflow, status: "confirmed")
      [ outflow, inflow ]
    end
end
