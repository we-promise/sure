module Zakat
  # Zakat payments are ordinary transactions in a "Zakat" category. The
  # category is created only when the user records a payment.
  class Payments
    CATEGORY_NAME = "Zakat".freeze
    CATEGORY_ICON = "hand-heart".freeze

    attr_reader :user, :family

    def initialize(user:, family:)
      @user = user
      @family = family
    end

    def category
      family.categories.find_by(name: CATEGORY_NAME)
    end

    def find_or_create_category!
      family.categories.find_or_create_by!(name: CATEGORY_NAME) do |category|
        category.color = Category::COLORS.first
        category.lucide_icon = CATEGORY_ICON
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
      family.categories.find_by!(name: CATEGORY_NAME)
    end

    # amount: a positive number in the account's currency. A payment is money
    # out, so the entry amount is positive.
    def record!(account:, amount:, date:)
      raise ArgumentError, "Zakat can only be paid from an account you own" unless owned_accounts.exists?(account.id)

      amount = BigDecimal(amount.to_s)
      raise ArgumentError, "Zakat payment must be greater than zero" unless amount.positive?

      # Created first and outside any transaction: on a concurrent insert the
      # rescue in find_or_create_category! needs a usable connection.
      zakat_category = find_or_create_category!

      entry = account.entries.create!(
        date: date,
        name: CATEGORY_NAME,
        amount: amount,
        currency: account.currency,
        entryable: Transaction.new(category: zakat_category)
      )

      entry.sync_account_later
      entry
    end

    # Sum of zakat payments from the user's own accounts dated from..to, in the
    # family currency. Each payment is converted on its own date; a payment
    # with no exchange rate raises Money::ConversionError rather than counting
    # as zero.
    def paid_between(from, to)
      zakat_category = category
      return Money.new(0, family.currency) unless zakat_category

      entries = Entry
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
        .where(transactions: { category_id: zakat_category.id })
        .where(account_id: owned_accounts.select(:id), date: from..to)

      entries.sum(Money.new(0, family.currency)) do |entry|
        Money.new(entry.amount.abs, entry.currency).exchange_to(family.currency, date: entry.date)
      end
    end

    private
      def owned_accounts
        family.accounts.where(owner_id: user.id)
      end
  end
end
