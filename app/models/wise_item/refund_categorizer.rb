# frozen_string_literal: true

# Gives each Wise card refund the category of the purchase it refunds.
#
# WiseActivity::Processor books a card refund (a CARD_PAYMENT activity that
# Wise describes as "Refunded", with money coming in) as its own inflow and
# keeps the purchase. Once a balance has statements, WiseStatement::Processor
# books it instead, as a CREDIT row sharing the purchase's "CARD-<id>"
# reference. Reports net refunds within a category
# (IncomeStatement::CategoryNetting, Budget), so once the refund has the
# purchase's category the pair stops counting as spending and income.
#
# Only certain pairs: the refund is uncategorized and not locked; the purchase
# is in the same account and currency, for exactly the refunded amount, on or
# up to WINDOW before the refund, and is the same card transaction (same
# "CARD-<id>") or, when none is and for an activity refund only, a card
# purchase with the same merchant name (one may hold the other's whole words,
# as "Vinted" / "Mgp*Vinted Vilnius", but "Aldi" is not "Rinaldi Bakery");
# exactly one purchase matches, and it has a category. A partial refund, or
# one that could be any of several purchases, is left as it is.
class WiseItem::RefundCategorizer
  WINDOW = 120.days
  # A shorter name inside a longer one is not taken as the same merchant.
  MIN_CONTAINED_LENGTH = 4
  CARD_REFERENCE_PREFIX = "CARD-"

  attr_reader :wise_item, :accounts

  # accounts: the Sure accounts whose refunds to categorize; all of the
  # item's by default. A caller that booked only some balances passes those,
  # so a balance another run is still booking is left to that run.
  def initialize(wise_item, accounts: nil)
    @wise_item = wise_item
    @accounts = accounts
  end

  # Returns how many refunds got a category.
  def categorize!
    refunds.find_each.count do |refund|
      purchase = purchase_for(refund)
      purchase && categorize(refund, purchase)
    end
  end

  private
    def refunds
      Transaction.joins(:entry)
                 .where(entries: { account_id: account_ids, source: "wise" })
                 .where("entries.amount < 0")
                 .where(category_id: nil)
                 .where(<<~SQL.squish, card_reference: "#{CARD_REFERENCE_PREFIX}%")
                   (transactions.extra -> 'wise' ->> 'activity_type' = 'CARD_PAYMENT'
                     AND transactions.extra -> 'wise' ->> 'description' = 'Refunded')
                   OR (transactions.extra -> 'wise' ->> 'statement_type' = 'CREDIT'
                     AND transactions.extra -> 'wise' ->> 'reference' LIKE :card_reference)
                 SQL
                 .enrichable(:category_id)
                 .includes(:entry)
    end

    def account_ids
      scope = wise_item.accounts
      scope = scope.where(id: Array(accounts).map { |account| account.try(:id) || account }) unless accounts.nil?
      scope.select(:id)
    end

    # The single purchase the refund can be of, when it has a category: the
    # purchase of its card transaction, else (an activity refund only, as a
    # statement row's name is Wise's description of the movement, not the
    # merchant) the card purchase from its merchant; a direct debit or other
    # outflow from the same merchant is never the purchase. Every match counts
    # towards that, categorized or not.
    def purchase_for(refund)
      entry = refund.entry
      candidates = Transaction.joins(:entry)
                              .where(entries: { account_id: entry.account_id, currency: entry.currency, amount: entry.amount.abs,
                                                date: (entry.date - WINDOW)..entry.date })
                              .where.not(id: refund.id)
                              .includes(:entry)
                              .to_a

      reference = card_reference(refund)
      matching = reference ? candidates.select { |purchase| card_reference(purchase) == reference } : []
      if matching.empty? && !statement_row?(refund)
        matching = candidates.select { |purchase| card_purchase?(purchase) && same_merchant?(purchase.entry.name, entry.name) }
      end
      return unless matching.one?

      purchase = matching.first
      purchase if purchase.category_id.present?
    end

    # Under a row lock, on the refund as it is now: it must still be an
    # uncategorized, unlocked card refund (a category a person set or locked
    # meanwhile stays), and must still match the same purchase. The category
    # written is the one that purchase has now, read again under the lock; a
    # purchase whose category was cleared meanwhile no longer matches. A
    # refund pruned, or a category deleted, meanwhile is skipped.
    def categorize(refund, purchase)
      refund.with_lock do
        next false unless refunds.exists?(refund.id)

        current = purchase_for(refund)
        current&.id == purchase.id &&
          refund.enrich_attribute(:category_id, current.category_id, source: "wise",
                                  metadata: { refund_of_entry_id: current.entry.id })
      end
    rescue ActiveRecord::RecordNotFound, ActiveRecord::InvalidForeignKey => e
      Rails.logger.warn("#{self.class.name} - Skipped refund transaction #{refund.id}: #{e.class}")
      false
    end

    # "CARD-<id>": a statement row's reference, or an activity's card
    # transaction (WiseItem::StatementMigration matches them the same way).
    def card_reference(transaction)
      wise = wise_extra(transaction)
      reference = wise["reference"].to_s
      return reference if reference.start_with?(CARD_REFERENCE_PREFIX)

      "#{CARD_REFERENCE_PREFIX}#{wise['resource_id']}" if wise["activity_type"] == "CARD_PAYMENT" && wise["resource_id"].present?
    end

    # A card transaction: an activity Wise typed CARD_PAYMENT, or a statement
    # row with a "CARD-<id>" reference.
    def card_purchase?(transaction)
      wise_extra(transaction)["activity_type"] == "CARD_PAYMENT" || card_reference(transaction).present?
    end

    def statement_row?(transaction)
      wise_extra(transaction)["statement_type"].present?
    end

    def wise_extra(transaction)
      wise = transaction.extra.is_a?(Hash) ? transaction.extra["wise"] : nil
      wise.is_a?(Hash) ? wise : {}
    end

    def same_merchant?(a, b)
      a = normalize(a)
      b = normalize(b)
      return false if a.empty? || b.empty?
      return true if a == b

      # Whole words only: normalize turns "*" and other punctuation into spaces.
      shorter, longer = [ a, b ].sort_by(&:length)
      shorter.length >= MIN_CONTAINED_LENGTH && " #{longer} ".include?(" #{shorter} ")
    end

    # Letters, marks and digits of any script; accents on Latin letters
    # dropped ("Café" is "cafe"), other scripts' marks (vowel signs) kept.
    def normalize(name)
      name.to_s.unicode_normalize(:nfkd).gsub(/(?<=\p{Latin})\p{M}+/, "").unicode_normalize(:nfkc).downcase
          .gsub(/[^\p{L}\p{M}\p{N} ]/, " ").squeeze(" ").strip
    end
end
