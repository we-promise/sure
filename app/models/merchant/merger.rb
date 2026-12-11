class Merchant::Merger
  class UnauthorizedMerchantError < StandardError; end
  # A source's recurring series can't move because the target already has a
  # series with the same account, amount and currency. Nothing is changed.
  class RecurringSeriesConflictError < StandardError; end
  # A rule splits transactions to a source, but rule splits can only name
  # family merchants, so the split rows can't follow a provider merchant
  # target. Nothing is changed.
  class SplitRuleConflictError < StandardError; end

  attr_reader :family, :target_merchant, :source_merchants, :merged_count

  def initialize(family:, target_merchant:, source_merchants:)
    @family = family
    @target_merchant = target_merchant
    @merged_count = 0

    validate_merchant_belongs_to_family!(target_merchant, "Target merchant")

    sources = Array(source_merchants)
    sources.each { |m| validate_merchant_belongs_to_family!(m, "Source merchant '#{m.name}'") }

    @source_merchants = sources.reject { |m| m.id == target_merchant.id }
  end

  private

    def validate_merchant_belongs_to_family!(merchant, label)
      return if family_merchant_ids.include?(merchant.id)

      raise UnauthorizedMerchantError, "#{label} does not belong to this family"
    end

    def family_merchant_ids
      @family_merchant_ids ||= begin
        family_ids = family.merchants.pluck(:id)
        assigned_ids = family.assigned_merchants.pluck(:id)
        (family_ids + assigned_ids).uniq
      end
    end

  public

  def merge!
    return false if source_merchants.empty?

    ensure_split_rules_can_follow!

    Merchant.transaction(requires_new: true) do
      source_merchants.each do |source|
        scope = family.transactions.where(merchant_id: source.id)

        # Protect the manual reassignment from being reverted on the next
        # provider sync (issue #1977). Must run before the merchant_id update
        # so the scope still matches the source merchant.
        Entry.mark_user_modified_for_transactions!(scope)

        # Reassign family's transactions to target
        scope.update_all(merchant_id: target_merchant.id)

        # Move the family's recurring series (bills, with their rules and
        # occurrences) before the source goes: destroying a FamilyMerchant
        # destroys its series.
        family.recurring_transactions.where(merchant_id: source.id).update_all(merchant_id: target_merchant.id, updated_at: Time.current)

        # Delete FamilyMerchant, keep ProviderMerchant (it may be used by other families)
        source.destroy! if source.is_a?(FamilyMerchant)

        @merged_count += 1
      end

      Rule.replace_merchant_references!(family, from: source_merchants.map(&:id), to: target_merchant.id)
    end

    true
  rescue ActiveRecord::RecordNotUnique => e
    raise unless e.message.include?("idx_recurring_txns_")

    # The whole merge ran in one transaction, so it was rolled back.
    @merged_count = 0
    raise RecurringSeriesConflictError,
      "#{target_merchant.name} already has a recurring transaction (possibly ended or inactive) " \
      "with the same account, amount and currency as one being merged"
  end

  private

    # Rule splits resolve merchants through Entry::SplitReferences, which only
    # accepts family merchants.
    def ensure_split_rules_can_follow!
      return if target_merchant.is_a?(FamilyMerchant)

      source_ids = source_merchants.map { |merchant| merchant.id.to_s.downcase }
      referenced = Rule::Action.where(rule_id: family.rules.select(:id), action_type: "split_transaction").any? do |action|
        config = Rule::ActionExecutor::SplitTransaction.parse_config(action.value)
        config && config["splits"].any? { |split| source_ids.include?(split["merchant_id"].to_s.downcase) }
      end
      return unless referenced

      raise SplitRuleConflictError,
        "A rule splits transactions to one of the merged merchants. Rule splits can only use your own " \
        "merchants, so merge into one of those, or edit the rule first."
    end
end
