# frozen_string_literal: true

# Turns a split into the value of a split rule action. Amounts become percentages of the charge,
# so the rule still applies when the next bill differs.
class Entry::SplitRuleSuggestion
  def initialize(entry)
    @entry = entry
  end

  # Nil when the split can't be a percentage rule: too few or too many parts, a part that goes
  # the other way (a refund) or rounds to 0%, or one with a merchant that rules can't offer.
  def action_value
    parts = entry.child_entries.in_split_order.includes(entryable: :tags).to_a
    limits = Rule::ActionExecutor::SplitTransaction
    return unless parts.size.between?(limits::MIN_SPLITS, limits::MAX_SPLITS)

    shares = parts[...-1].map { |part| (part.amount * 100 / entry.amount).round(2) }
    shares << 100 - shares.sum
    return unless shares.all?(&:positive?) && parts.all? { |part| part.amount * entry.amount > 0 }

    return unless parts.all? { |part| rule_can_keep_merchant?(part) }

    { splits: parts.zip(shares).map { |part, share| row(part, share) } }.to_json
  end

  private
    attr_reader :entry

    # A part's own merchant can be a provider's, but the rule form only lists the family's and
    # would silently drop any other.
    def rule_can_keep_merchant?(part)
      id = part.entryable.merchant_id
      id.nil? || id == entry.entryable.merchant_id || entry.account.family.merchants.exists?(id)
    end

    def row(part, share)
      {
        name: part.name,
        type: "percentage",
        share: share.to_s("F"),
        category_id: part.entryable.category_id,
        merchant_id: (part.entryable.merchant_id unless part.entryable.merchant_id == entry.entryable.merchant_id),
        tag_ids: part.entryable.tag_ids
      }
    end
end
