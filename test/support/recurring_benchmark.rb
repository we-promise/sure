# Measures how well recurring detection tells bills from other payments, on made-up payment
# histories (test/fixtures/files/recurring_benchmark/recipes.yaml). It runs the app's own pipeline
# and only looks at what gets suggested, so it stays valid when detection is rewritten.
#
# Every history gets its own account, which lets one pipeline run cover all of them.
class RecurringBenchmark
  # These end in .yaml because every .yml below test/fixtures is loaded into the database.
  FILES = Rails.root.join("test/fixtures/files/recurring_benchmark")
  AMOUNT_ROUNDING = BigDecimal("0.01")

  # found, missed and wrong count bills; correct counts histories where all of them were found and
  # nothing else was suggested.
  Score = Data.define(:histories, :correct, :found, :missed, :wrong)

  Suggestion = Data.define(:frequency, :amount, :income)

  def self.recipes
    YAML.safe_load_file(FILES.join("recipes.yaml"), permitted_classes: [ Date ])
  end

  attr_reader :family, :histories

  def initialize(family, histories)
    @family = family
    @histories = histories
  end

  # Scores by case name.
  def run
    accounts = store_histories
    RecurringTransaction::Pipeline.new(family).run!
    suggestions = family.recurring_transactions.suggested.includes(:recurrence_rules).group_by(&:account_id)

    histories.zip(accounts)
             .map { |history, account_id| [ history.case_name, judge(history, suggestions.fetch(account_id, [])) ] }
             .group_by(&:first)
             .transform_values { |judged| total(judged.map(&:last)) }
  end

  private
    def store_histories
      merchants = merchant_ids
      accounts = histories.map { SecureRandom.uuid }
      transactions = []
      entries = []

      histories.zip(accounts) do |history, account_id|
        history.payments.each do |payment|
          transaction_id = SecureRandom.uuid
          transactions << { id: transaction_id, merchant_id: (merchants.fetch(history.provider) if history.merchant) }
          entries << {
            account_id: account_id, entryable_type: "Transaction", entryable_id: transaction_id, name: payment.name,
            date: payment.date, currency: "EUR", amount: history.income ? -payment.amount : payment.amount
          }
        end
      end

      Account.insert_all!(accounts.map { |id| { id: id, family_id: family.id, name: "Benchmark", currency: "EUR", accountable_type: "Depository" } })
      transactions.each_slice(5_000) { |rows| Transaction.insert_all!(rows) }
      entries.each_slice(5_000) { |rows| Entry.insert_all!(rows) }
      accounts
    end

    def merchant_ids
      histories.select(&:merchant).map(&:provider).uniq.index_with { |name| family.merchants.create!(name: name).id }
    end

    # Pairs each expected bill with one suggestion of the same kind and frequency, at a price that
    # was paid.
    def judge(history, recurring_transactions)
      # The app stores income as negative. A suggestion in the wrong direction stays negative here
      # and matches no price.
      direction = history.income ? -1 : 1
      suggestions = recurring_transactions.map do |recurring|
        Suggestion.new(frequency: frequency_of(recurring), amount: recurring.amount * direction, income: recurring.typed_income?)
      end
      expected = history.expected.size

      found = history.expected.count do |series|
        match = suggestions.index { |suggestion| suggestion.income == history.income && matches?(series, suggestion) }
        suggestions.delete_at(match) if match
      end

      Score.new(histories: 1, correct: found == expected && suggestions.empty? ? 1 : 0,
                found: found, missed: expected - found, wrong: suggestions.size)
    end

    def matches?(series, suggestion)
      series.frequency == suggestion.frequency &&
        series.amounts.any? { |amount| (amount - suggestion.amount).abs <= AMOUNT_ROUNDING }
    end

    def frequency_of(recurring)
      preset = RecurringTransaction::FrequencyPreset.detect(recurring)
      return "four_weekly" if preset.interval == 4 && preset.interval_unit == "weekly"

      preset.key
    end

    def total(scores)
      Score.new(**Score.members.index_with { |member| scores.sum(&member) })
    end
end

require_relative "recurring_benchmark/generator"
