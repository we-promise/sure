# Probes for which transactions a rule's AI actions hand to the provider.
# Needs EntriesTestHelper.
module AiRuleScopeTestHelper
  # One uncategorized transaction in each kind of account of dylan_family: the admin's account
  # shared with the member (full control), the admin's credit card shared with the member read
  # only, one the admin keeps private, and one the member keeps private.
  def ai_scope_probes
    member_account = families(:dylan_family).accounts.create!(name: "Member private", balance: 0, currency: "USD",
                                                              owner: users(:family_member), accountable: Depository.new)

    {
      shared: create_transaction(account: accounts(:depository), name: "AI scope probe shared").entryable_id,
      read_only: create_transaction(account: accounts(:credit_card), name: "AI scope probe read only").entryable_id,
      admin_private: create_transaction(account: accounts(:connected), name: "AI scope probe admin").entryable_id,
      member_private: create_transaction(account: member_account, name: "AI scope probe member").entryable_id
    }
  end

  # An AI rule over the probes, with AI routed so its actions queue (use_ai_routes).
  def ai_scope_rule(action_type = "auto_categorize", active: true)
    use_ai_routes
    families(:dylan_family).rules.create!(
      name: "AI scope",
      resource_type: "transaction",
      active: active,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "AI scope probe") ],
      actions: [ Rule::Action.new(action_type: action_type) ]
    )
  end

  # The transaction ids the rule runs queued for the AI so far (Ai::GenerationRun items).
  def ai_batch_ids(feature = :categorize)
    Ai::GenerationRun::Item.where(run_id: Ai::GenerationRun.where(feature: feature.to_s).select(:id)).pluck(:item_id).sort
  end
end
