require "test_helper"

# Every read tool answers from the caller's own family. A user in another
# family must not see a single id or account name from this one, whatever the
# tool and whatever it is asked.
class Assistant::Function::FamilyScopeTest < ActiveSupport::TestCase
  READ_TOOLS = [
    Assistant::Function::GetAccounts,
    Assistant::Function::GetBalanceSheet,
    Assistant::Function::GetIncomeStatement,
    Assistant::Function::GetTransactions,
    Assistant::Function::GetUncategorizedTransactions,
    Assistant::Function::GetBudget,
    Assistant::Function::GetRecurringTransactions,
    Assistant::Function::GetBills,
    Assistant::Function::GetCategories,
    Assistant::Function::GetMerchants,
    Assistant::Function::GetTags,
    Assistant::Function::GetHoldings,
    Assistant::Function::GetRules
  ].freeze

  setup do
    @other_family = families(:dylan_family)
    @outsider = users(:empty)
    assert_not_equal @other_family, @outsider.family
  end

  test "read tools return nothing from another family" do
    READ_TOOLS.each do |tool|
      payload = tool.new(@outsider).call(widest_args_for(tool)).to_json

      other_family_ids.each do |id|
        assert_not_includes payload, id, "#{tool.name} returned id #{id} from another family"
      end
      @other_family.accounts.pluck(:name).each do |name|
        assert_not_includes payload, name, "#{tool.name} returned account #{name} from another family"
      end
    end
  end

  test "searching by another family's names finds nothing" do
    transaction = transactions(:one)
    filters = {
      "accounts" => [ transaction.entry.account.name ],
      "categories" => [ transaction.category.name ]
    }

    own = Assistant::Function::GetTransactions.new(users(:family_admin)).call(filters)
    assert_includes own[:transactions].map { |row| row[:id] }, transaction.id, "the filters have to match something for its owner"

    result = Assistant::Function::GetTransactions.new(@outsider).call(filters)

    assert_equal 0, result[:total_results]
    assert_empty result[:transactions]
  end

  test "an id from another family is reported as not found and changes nothing" do
    entry = @other_family.entries.where(entryable_type: "Transaction").first

    result = Assistant::Function::UpdateTransaction.new(@outsider).call(
      "id" => entry.entryable_id, "notes" => "changed"
    )

    assert_equal "not_found", result[:error]
    assert_not_equal "changed", entry.reload.notes
  end

  private
    # Arguments that ask for as much as the tool can return, so a scope gap
    # cannot hide behind a narrow default window.
    def widest_args_for(tool)
      case tool.name
      when "get_income_statement"
        { "start_date" => "2000-01-01", "end_date" => Date.current.iso8601 }
      when "get_transactions"
        { "page_size" => Assistant::Function::MAX_PAGE_SIZE }
      when "get_recurring_transactions"
        { "status" => "all" }
      else
        {}
      end
    end

    def other_family_ids
      @other_family_ids ||= [
        *@other_family.accounts.pluck(:id),
        *@other_family.entries.pluck(:id),
        *@other_family.categories.pluck(:id),
        *@other_family.merchants.pluck(:id),
        *@other_family.recurring_transactions.pluck(:id)
      ].map(&:to_s)
    end
end
