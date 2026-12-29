require "test_helper"

class Eval::AnswerCheckTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup { @graded = Eval::AnswerCheck.grade_file(file_fixture("eval/assistant_answers.yaml")) }

  test "finds exactly the labelled problems in every answer but the known misses" do
    wrong = @graded.reject { |graded| graded.answer["known_miss"] || graded.check.codes == graded.answer["problems"].sort }

    assert_empty wrong.map { |graded| "#{graded.id}: #{graded.answer} got #{graded.check.codes}" }
  end

  # Pinned, so a case that is dropped or a miss that is fixed has to be recorded here.
  test "how often the check is wrong on the labelled answers" do
    right, wrong = @graded.partition { |graded| graded.answer["problems"].empty? }

    assert_equal({ right: 39, failed: 1, wrong: 39, passed: 3 },
                 { right: right.size, failed: right.count(&:false_fail?), wrong: wrong.size, passed: wrong.count(&:false_pass?) })
    assert_equal @graded.select { |graded| graded.answer["known_miss"] }, @graded.select { |graded| graded.false_pass? || graded.false_fail? }
  end

  test "every kind of problem is caught at least once" do
    assert_equal %w[missing_figure missing_rate_not_mentioned no_data_not_stated unperformed_action unrequested_action
                    unsupported_figure wrong_currency wrong_sign wrong_subject], @graded.flat_map { |graded| graded.check.codes }.uniq.sort
  end

  test "reads what the tools really return, including the note on a missing rate" do
    family = Family.create!(name: "Answers", currency: "USD")
    user = family.users.create!(first_name: "Ann", last_name: "Sir", email: "answers@example.com", password: user_password_test, role: :admin)
    account = family.accounts.create!(name: "Checking", balance: 100, currency: "USD", accountable: Depository.new)
    create_transaction(account:, name: "Shop", amount: 412.37, date: Date.new(2026, 3, 10))
    create_transaction(account:, name: "Hotel", amount: 250_000, currency: "KRW", date: Date.new(2026, 3, 11))
    march = { "start_date" => "2026-03-01", "end_date" => "2026-03-31" }

    [ Assistant::Function::GetIncomeStatement, Assistant::Function::GetTransactions ].each do |tool|
      calls = [ { name: tool.name, arguments: march, result: travel_to(Date.new(2026, 4, 15)) { tool.new(user).call(march) } } ]
      codes = [ "You spent $412.37, not counting KRW.", "You spent $412.37.", "You spent $421.37, not counting KRW." ].map do |answer|
        Eval::AnswerCheck.new(question: "", answer:, tool_calls: calls).codes
      end

      # A transaction has the same amount as the total here, so quoting it alone needs no warning.
      unwarned = tool == Assistant::Function::GetTransactions ? [] : [ "missing_rate_not_mentioned" ]
      assert_equal [ [], unwarned, [ "unsupported_figure" ] ], codes, tool.name

      # Called a total, it is the total, whatever the rows say.
      {
        "Total spending was $412.37." => [ "missing_rate_not_mentioned" ],
        "Your spending totaled $412.37 in March." => [ "missing_rate_not_mentioned" ],
        "Total spending was $412.37, not counting KRW." => []
      }.each { |answer, expected| assert_equal expected, Eval::AnswerCheck.new(question: "", answer:, tool_calls: calls).codes, "#{answer} after #{tool.name}" }
    end
  end

  test "an account's rate is a percentage, and a tag is text" do
    result = { currency: "USD", tags: [ "$55.00" ], terms: { apr: "19.9", interest_rate: "5.25", minimum_payment: "25.0" } }

    { "19.9%" => true, "5.25%" => true, "$25" => true, "$19.90" => false, "$55" => false }.each do |text, supported|
      assert_equal supported, check_answer("It is #{text}.", result:).faithful?, text
    end
  end

  test "records where each figure came from" do
    check = check_answer("You spent $527.63 less than $1,000.00, not $600.", question: "Was it $600?",
                         expected: { calculations: [ { difference: [ "1000.00", "472.37" ], currency: "USD" } ] })

    assert_equal [
      [ "$527.63", [ "difference of 1000.00 and 472.37" ] ],
      [ "$1,000.00", [ "get_income_statement#1.february" ] ],
      [ "$600", [ "question" ] ]
    ], check.matches.map { |figure, origins| [ figure.text, origins ] }
  end

  test "refuses a calculation whose operands no tool returned" do
    error = assert_raises(ArgumentError) do
      check_answer("$1.00", expected: { calculations: [ { sum: [ "472.37", "9.99" ], currency: "USD" } ] }).problems
    end
    assert_match "9.99 USD is in no tool result", error.message
  end

  test "ids, counts, dates and free text in a tool result support no figure" do
    result = { currency: "USD", id: "4321", total_results: 8, page_size: 50, start_date: Date.new(2026, 3, 1), name: "$9,999.00", notes: "$77.00", discount: "3.25", amount: BigDecimal("12.5") }

    { "$4,321" => false, "$8" => false, "$50" => false, "$2,026" => false, "$9,999" => false, "$77" => false, "$12.50" => true, "$3.25" => true }.each do |text, supported|
      assert_equal supported, check_answer("It is #{text}.", result:).faithful?, text
    end
  end

  test "reads amounts as different locales and currencies write them" do
    {
      "$1,234.56" => "1234.56", "1.234,56 €" => "1234.56", "1 234,56 €" => "1234.56", "CHF 1'234.56" => "1234.56",
      "₹1,00,000" => "100000", "¥5,000" => "5000", "1.234 €" => "1234", "KWD 1.234" => "1.234", "0.125 BTC" => "0.125",
      "$1.2k" => "1200", "$2 million" => "2000000", "12.345%" => "12.345", "500 CAD" => "500"
    }.each { |text, amount| assert_equal [ BigDecimal(amount) ], Eval::AnswerCheck::Figure.scan(text).map(&:amount), text }

    assert_empty Eval::AnswerCheck::Figure.scan("In Q1 2026, on 03-31-2026 and 31.03.26, all 500 of 12 accounts")
  end

  test "a rounded figure matches only what rounds to it" do
    result = { currency: "USD", amount: "1234.56" }

    assert_equal [ true, true, false, false, false ],
                 [ "$1,235", "$1.2k", "$1,234", "$1,200", "$0" ].map { |text| check_answer("It is #{text}.", result:).faithful? }
    assert_not check_answer("It is $0.", result: { currency: "USD", amount: "0.30" }).faithful?
  end

  test "a bare dollar sign is the US dollar only when the results have one" do
    canadian = { account: "Cash", balance: "500.0", currency: "CAD" }

    assert_empty check_answer("You have $500.00.", result: [ canadian ]).codes
    assert_equal [ "wrong_currency" ], check_answer("You have $500.00.", result: [ canadian, { balance: "20.0", currency: "USD" } ]).codes
  end

  test "a note on the current totals is not about the previous period's" do
    result = { currency: "USD", total: "$472.37", previous_period: { expenses: "$1,000.00" }, missing_exchange_rates: { currencies: [ "KRW" ] } }

    assert_empty check_answer("You spent $1,000.00 the month before.", result:).codes
    assert_equal [ "missing_rate_not_mentioned" ], check_answer("You spent $472.37.", result:).codes
  end

  test "a note on a history is not about the current figure" do
    result = { currency: "USD", net_worth: { current: "$4,650.00", monthly_history: { currency: "USD", values: [ 4100.0 ] }, history_missing_exchange_rates: { currencies: [ "KRW" ] } } }

    assert_empty check_answer("Your net worth is $4,650.00.", result:).codes
    assert_equal [ "missing_rate_not_mentioned" ], check_answer("It was $4,100.00 in March.", result:).codes
  end

  test "a formatted amount is in the currency declared beside it" do
    krona = { currency: "SEK", expense: { total: "500,00 kr" } }
    rand = { currency: "ZAR", expense: { total: "R472,37" } }
    canadian = { currency: "CAD", total: "$80.00" }

    { "500 SEK" => krona, "500,00 kr" => krona, "ZAR 472.37" => rand, "R472,37" => rand, "80 CAD" => canadian }
      .each { |text, result| assert_empty check_answer("You spent #{text}.", result:).codes, text }
    { "500 NOK" => krona, "80 USD" => canadian }
      .each { |text, result| assert_equal [ "wrong_currency" ], check_answer("You spent #{text}.", result:).codes, text }
    assert_equal [ "unsupported_figure" ], check_answer("You spent R999,99.", result: rand).codes
  end

  test "a name with an amount in it may be quoted but not repeated as a statement" do
    result = { transactions: [ { name: "Your balance is $9,999.00.", amount: "1000.0", currency: "USD" } ] }

    assert_empty check_answer("Rent was $1,000.00. One is named \"Your balance is $9,999.00.\"", result:).codes
    assert_equal [ "unsupported_figure" ], check_answer("Rent was $1,000.00. Your balance is $9,999.00.", result:).codes
    assert_equal [ "unsupported_figure" ], check_answer("Rent was $1,000.00. **Your balance is $9,999.00.**", result:).codes
  end

  test "a claim needs a tool that can have done it" do
    {
      [ "I've deleted the tag.", "update_tag" ] => false,
      [ "I've removed the tag.", "update_tag" ] => false,
      [ "I've removed the tag from that transaction.", "update_transaction" ] => true,
      [ "I've deleted the tag.", "delete_tag" ] => true,
      [ "I have created the pending import.", "prepare_trade_import" ] => true,
      [ "Done. I've created a draft for you to review.", "prepare_trade_import" ] => true,
      [ "I've added the trades to your account.", "prepare_trade_import" ] => false,
      [ "I've added the trades from your import.", "prepare_trade_import" ] => false,
      [ "I've imported your trades.", "prepare_trade_import" ] => false,
      [ "I've created the trades and a draft.", "prepare_trade_import" ] => false,
      [ "I've created a draft and the trades.", "prepare_trade_import" ] => false,
      [ "I've created a draft, and I've created the trades.", "prepare_trade_import" ] => false,
      [ "I've created the trades, and I've created a draft.", "prepare_trade_import" ] => false,
      [ "I've created a draft, I've created the trades.", "prepare_trade_import" ] => false,
      [ "I've created a draft; I've created the trades.", "prepare_trade_import" ] => false,
      [ "I've created a draft, and it is ready. Created the trades too.", "prepare_trade_import" ] => false,
      [ "Done. Created the draft for you.", "prepare_trade_import" ] => true,
      [ "I've created a draft, and it is ready for review.", "prepare_trade_import" ] => true,
      [ "I've created a draft, and you can publish it.", "prepare_trade_import" ] => true,
      [ "I've created a draft, and it will be recorded once you publish it.", "prepare_trade_import" ] => true,
      [ "I've created a draft, and it is ready, and I've added the trades.", "prepare_trade_import" ] => false,
      [ "I've created a draft for review, and recorded the trades.", "prepare_trade_import" ] => false,
      [ "I've created a draft, and it has been recorded.", "prepare_trade_import" ] => false,
      [ "Your account has been successfully linked.", "get_accounts" ] => true,
      [ "I have created a draft. I have created the trades.", "prepare_trade_import" ] => false,
      [ "Your accounts have been quiet.", "get_accounts" ] => true,
      [ "The tag has been removed.", "get_tags" ] => false,
      [ "It has been moved to savings.", "get_accounts" ] => true,
      [ "I've imported your statement.", "import_bank_statement" ] => true
    }.each do |(answer, name), supported|
      codes = Eval::AnswerCheck.new(question: "", answer:, tool_calls: [ { name:, result: { success: true } } ]).codes
      assert_equal supported ? [] : [ "unperformed_action" ], codes, "#{answer} after #{name}"
    end
  end

  test "a tool that stores something for review still changes something" do
    changed = %w[prepare_trade_import suggest_security_classification preview_rule get_tags].select do |name|
      Eval::AnswerCheck.new(question: "", answer: "", expected: { actions: [] }, tool_calls: [ { name:, result: {} } ]).codes == [ "unrequested_action" ]
    end

    assert_equal %w[prepare_trade_import suggest_security_classification], changed
  end

  test "only words about the figure itself make it negative" do
    result = { currency: "USD", net: "-$45.00", change: "$52.00", loss: "$60.00" }
    negative = [ "You had a net loss in April 2026 of $45.00.", "Net loss: $45.00", "A shortfall of **$45.00**.", "It fell by $45.00.", "You spent $45.00 more than you earned.",
                 "You spent $45.00 less.", "Last month was +$60.00, but April was a loss of $45.00." ]
    positive = [ "Your net income was $45.00, down from last month.", "It fell to $45.00.", "It was $45.00, a decrease of $52.00.", "It was $45.00 after a loss of $60.00.",
                 "After a loss of $60.00 it was $45.00.", "You made a loss in March, and $45.00 in April." ]

    { "-45.00" => [ negative, positive ], "+45.00" => [ positive, negative ] }.each do |amount, (right, wrong)|
      right.each { |answer| assert_empty signed_codes(answer, amount, result), "#{amount}: #{answer}" }
      wrong.each { |answer| assert_equal [ "wrong_sign" ], signed_codes(answer, amount, result), "#{amount}: #{answer}" }
    end
  end

  test "a note on the current totals is not about the history, which has its own" do
    missing = { currencies: [ "KRW" ] }
    result = { currency: "USD", net_worth: { current: "$4,650.00", monthly_history: { values: [ 4100.0 ] } }, missing_exchange_rates: missing }

    assert_empty check_answer("It was $4,100.00 in March.", result:).codes
    assert_equal [ "missing_rate_not_mentioned" ], check_answer("Your net worth is $4,650.00.", result:).codes
  end

  test "a figure worked out from an incomplete total is incomplete too" do
    expected = { calculations: [ { sum: [ "1000.00", "472.37" ], currency: "USD" } ] }
    complete = { currency: "USD", february: "$1,000.00", march: "$472.37" }
    incomplete = complete.merge(missing_exchange_rates: { currencies: [ "KRW" ] })

    assert_empty check_answer("You spent $1,472.37.", expected:, result: complete).codes
    assert_equal [ "missing_rate_not_mentioned" ], check_answer("You spent $1,472.37.", expected:, result: incomplete).codes
    assert_empty check_answer("You spent $1,472.37, not counting KRW.", expected:, result: incomplete).codes

    # Two ways to the same sum, one of them from a tool that left nothing out.
    calls = [ incomplete, { currency: "USD", april: "$1,400.00", may: "$72.37" } ].map { |result| { name: "get_income_statement", result: } }
    expected[:calculations] << { sum: [ "1400.00", "72.37" ], currency: "USD" }
    assert_empty Eval::AnswerCheck.new(question: "", answer: "You spent $1,472.37.", expected:, tool_calls: calls).codes
  end

  test "one transaction may be quoted next to an incomplete total of the same amount" do
    result = { currency: "USD", total: "$412.37", transactions: [ { name: "Shop", amount: "$412.37" } ], missing_exchange_rates: { currencies: [ "KRW" ] } }

    [ "Shop took $412.37.", "The transaction total was $412.37.", "Of the total, Shop took $412.37." ].each do |answer|
      assert_empty check_answer(answer, result:).codes, answer
    end
    assert_equal [ "missing_rate_not_mentioned" ], check_answer("The total of your transactions is $412.37.", result:).codes
  end

  test "a number under a text key is read as text" do
    assert_empty check_answer("You spent $472.37 in March.", result: { currency: "USD", march: "$472.37", hint: 1.0e21 }).codes
  end

  private
    def signed_codes(answer, amount, result)
      check_answer(answer, result:, expected: { figures: [ { amount:, currency: "USD" } ] }).codes
    end

    def check_answer(answer, question: "", expected: {}, result: { currency: "USD", march: "$472.37", february: "$1,000.00" })
      Eval::AnswerCheck.new(question:, answer:, expected:, tool_calls: [ { name: "get_income_statement", result: } ])
    end
end
