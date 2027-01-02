# What tagged transactions put into goal links. A link with a `fill_tag` is not
# given an amount: it holds the deposits on its account that carry the tag,
# less the expenses there that carry it too.
#
# Read live rather than stored, so editing, splitting, excluding or retagging a
# transaction needs no callback and cannot leave a stale figure behind.
class Goal::TagFill
  # `missing_currencies` are those left out of the sums for want of a rate.
  Amount = Data.define(:deposited, :withdrawn, :missing_currencies) do
    def initialize(deposited: 0.to_d, withdrawn: 0.to_d, missing_currencies: []) = super

    # What the link holds.
    def amount = deposited - spent

    # Tagged expenses past the deposits were paid with other money.
    def spent = [ withdrawn, deposited ].min
  end

  class << self
    # { goal_account_id => Amount } for the tag-filled links in `goal_accounts`,
    # in each account's currency. One query, however many links. With `since`,
    # only the transactions from that date on.
    def for_links(goal_accounts, since: nil)
      links = GoalAccount.where(id: goal_accounts.select(:id)).where.not(fill_tag_id: nil)
                         .joins(:account)
                         .pluck(:id, :account_id, :fill_tag_id, "accounts.currency")
      return {} if links.empty?

      filled = totals(account_ids: links.map(&:second).uniq, tag_ids: links.map(&:third).uniq, since: since,
                      currencies: links.to_h { |link| [ link.second, link.fourth ] })

      links.to_h { |id, account_id, tag_id, _currency| [ id, filled.dig(account_id, tag_id) || Amount.new ] }
    end

    # { account_id => { tag_id => Amount } }: what each tag would fill on each
    # account, for the goal form to show before anything is saved.
    def preview(accounts)
      totals(account_ids: accounts.map(&:id), currencies: accounts.to_h { |a| [ a.id, a.currency ] })
    end

    private
      # Inflows carry a negative amount, hence the grouping by sign. A split
      # parent is excluded, so its parts are counted in its place and never
      # beside it.
      #
      # Foreign amounts are converted as Balance::SyncCache does, at their own
      # rate or else the one of their date, so a goal holds what the account
      # received and does not drift with the market. Only those are grouped by
      # date and rate; the rest stay one row per tag.
      def totals(account_ids:, currencies:, tag_ids: nil, since: nil)
        scope = Entry.unscoped
          .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
          .joins("INNER JOIN taggings ON taggings.taggable_id = transactions.id AND taggings.taggable_type = 'Transaction'")
          .joins("INNER JOIN accounts ON accounts.id = entries.account_id")
          .where(account_id: account_ids, excluded: false)
          .merge(Entry.unscoped.excluding_scheduled)
          .merge(Transaction.excluding_pending)
        scope = scope.where(taggings: { tag_id: tag_ids }) if tag_ids
        scope = scope.where(date: since..) if since

        sums = scope.group("entries.account_id", "taggings.tag_id", "entries.currency", Arel.sql("SIGN(entries.amount)"),
                    Arel.sql("CASE WHEN entries.currency <> accounts.currency THEN entries.date END"),
                    Arel.sql("CASE WHEN entries.currency <> accounts.currency THEN transactions.extra ->> 'exchange_rate' END"))
                    .sum("-entries.amount")

        converter = Goal::CurrencyConverter.new
        converter.preload(sums.keys.filter_map { |account_id, _, currency, _, date, rate| [ currency, currencies.fetch(account_id), date ] if date && rate.blank? })

        sums.each_with_object({}) do |((account_id, tag_id, currency, _, date, rate), sum), result|
          by_tag = (result[account_id] ||= {})
          by_tag[tag_id] = add(by_tag[tag_id] || Amount.new, Money.new(sum, currency), currencies.fetch(account_id), converter, date: date, rate: rate)
        end
      end

      def add(current, money, currency, converter, date:, rate:)
        converted = if rate.present?
          money.exchange_to(currency, custom_rate: rate)
        else
          converter.convert(money, to: currency, date: date || Date.current)
        end
        amount = converted.amount.to_d
        amount.negative? ? current.with(withdrawn: current.withdrawn - amount) : current.with(deposited: current.deposited + amount)
      rescue Money::ConversionError => e
        current.with(missing_currencies: current.missing_currencies | [ e.from_currency ])
      end
  end
end
