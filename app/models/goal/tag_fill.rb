# What tagged deposits put into goal links. A link with a `fill_tag` is not
# given an amount: it holds the deposits on its account that carry the tag,
# less what was already spent from it (`fill_released_amount`).
#
# Read live rather than stored, so editing, splitting, excluding or retagging a
# transaction needs no callback and cannot leave a stale figure behind.
class Goal::TagFill
  # `missing_currencies` are those left out of `amount` for want of a rate.
  Amount = Data.define(:amount, :missing_currencies)

  class << self
    # { goal_account_id => Amount } for the tag-filled links in `goal_accounts`,
    # in each account's currency. One query, however many links.
    def for_links(goal_accounts)
      links = GoalAccount.where(id: goal_accounts.select(:id)).where.not(fill_tag_id: nil)
                         .joins(:account)
                         .pluck(:id, :account_id, :fill_tag_id, :fill_released_amount, "accounts.currency")
      return {} if links.empty?

      filled = totals(account_ids: links.map(&:second).uniq, tag_ids: links.map(&:third).uniq,
                      currencies: links.to_h { |link| [ link.second, link.fifth ] })

      links.to_h do |id, account_id, tag_id, released, _currency|
        total = filled.dig(account_id, tag_id) || Amount.new(amount: 0.to_d, missing_currencies: [])
        [ id, total.with(amount: [ total.amount - released, 0.to_d ].max) ]
      end
    end

    # { account_id => { tag_id => amount } }: what each tag would fill on each
    # account, for the goal form to show before anything is saved.
    def preview(accounts)
      totals(account_ids: accounts.map(&:id), currencies: accounts.to_h { |a| [ a.id, a.currency ] })
        .transform_values { |by_tag| by_tag.transform_values(&:amount) }
    end

    private
      # Inflows carry a negative amount. A split parent is excluded, so its
      # parts are counted in its place and never beside it.
      def totals(account_ids:, currencies:, tag_ids: nil)
        scope = Entry.unscoped
          .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
          .joins("INNER JOIN taggings ON taggings.taggable_id = transactions.id AND taggings.taggable_type = 'Transaction'")
          .where(account_id: account_ids, excluded: false)
          .where("entries.amount < 0")
          .merge(Entry.unscoped.excluding_scheduled)
          .merge(Transaction.excluding_pending)
        scope = scope.where(taggings: { tag_id: tag_ids }) if tag_ids

        converter = Goal::CurrencyConverter.new
        scope.group("entries.account_id", "taggings.tag_id", "entries.currency").sum("-entries.amount")
             .each_with_object({}) do |((account_id, tag_id, currency), sum), result|
          by_tag = (result[account_id] ||= {})
          current = by_tag[tag_id] || Amount.new(amount: 0.to_d, missing_currencies: [])
          by_tag[tag_id] = add(current, Money.new(sum, currency), currencies.fetch(account_id), converter)
        end
      end

      def add(current, money, currency, converter)
        current.with(amount: current.amount + converter.convert(money, to: currency).amount.to_d)
      rescue Money::ConversionError => e
        current.with(missing_currencies: current.missing_currencies | [ e.from_currency ])
      end
  end
end
