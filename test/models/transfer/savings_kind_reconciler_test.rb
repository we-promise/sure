require "test_helper"

class Transfer::SavingsKindReconcilerTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @term_deposit = @family.accounts.create!(
      name: "Term deposit", balance: 0, currency: "USD",
      accountable: Depository.new(subtype: "cd"), available_on: 1.year.from_now.to_date
    )
  end

  test "reclassifies an older transfer into a locked deposit as saving" do
    transfer = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")

    result = Transfer::SavingsKindReconciler.new.run

    assert_equal "investment_contribution", transfer.outflow_transaction.reload.kind
    assert_equal "funds_movement", transfer.inflow_transaction.reload.kind
    assert_equal({ "funds_movement->investment_contribution" => 1, "category->investment_contributions" => 1 }, result.changed)
  end

  test "gives a reclassified saving the Investment Contributions category" do
    category = ensure_investment_contributions_category(@family)
    transfer = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")
    transfer.outflow_transaction.update_columns(category_id: nil)

    Transfer::SavingsKindReconciler.new.run

    assert_equal category, transfer.outflow_transaction.reload.category
  end

  test "reclassifies a saving without filling a category the user locked as empty" do
    transfer = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")
    transfer.outflow_transaction.lock_attr!(:category_id)

    result = Transfer::SavingsKindReconciler.new.run

    assert_equal "investment_contribution", transfer.outflow_transaction.reload.kind
    assert_nil transfer.outflow_transaction.category_id
    assert_equal({ "funds_movement->investment_contribution" => 1 }, result.changed)
  end

  test "leaves pending suggestions alone" do
    transfer = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")
    transfer.update_columns(status: "pending")

    assert_equal 0, Transfer::SavingsKindReconciler.new.run.checked
    assert_equal "funds_movement", transfer.outflow_transaction.reload.kind
  end

  test "leaves a transfer booked after the release date alone" do
    @term_deposit.update!(available_on: 1.month.ago.to_date)
    transfer = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")

    assert_empty Transfer::SavingsKindReconciler.new.run.changed
    assert_equal "funds_movement", transfer.outflow_transaction.reload.kind
  end

  test "leaves transfers into instant-access accounts alone" do
    savings = @family.accounts.create!(name: "Savings", balance: 0, currency: "USD", accountable: Depository.new(subtype: "savings"))
    transfer = create_transfer(from: accounts(:depository), to: savings, outflow_kind: "funds_movement")

    assert_empty Transfer::SavingsKindReconciler.new.run.changed
    assert_equal "funds_movement", transfer.outflow_transaction.reload.kind
  end

  test "takes the saving kind and category back once the account is available" do
    category = ensure_investment_contributions_category(@family)
    transfer = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")
    Transfer::SavingsKindReconciler.new.run
    assert_equal "investment_contribution", transfer.outflow_transaction.reload.kind
    assert_equal category, transfer.outflow_transaction.category

    @term_deposit.update!(liquidity_choice: "immediate")
    result = Transfer::SavingsKindReconciler.new.run

    assert_equal "funds_movement", transfer.outflow_transaction.reload.kind
    assert_nil transfer.outflow_transaction.category
    assert_equal({ "investment_contribution->funds_movement" => 1 }, result.changed)
  end

  test "keeps kinds the user chose and locked kinds" do
    one_time = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "one_time")
    locked = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")
    locked.outflow_transaction.lock_attr!(:kind)

    Transfer::SavingsKindReconciler.new.run

    assert_equal "one_time", one_time.outflow_transaction.reload.kind
    assert_equal "funds_movement", locked.outflow_transaction.reload.kind
  end

  test "dry run reports without writing and a real run is idempotent" do
    transfer = create_transfer(from: accounts(:depository), to: @term_deposit, outflow_kind: "funds_movement")

    preview = Transfer::SavingsKindReconciler.new(dry_run: true).run
    assert_equal({ "funds_movement->investment_contribution" => 1, "category->investment_contributions" => 1 }, preview.changed)
    assert_equal "funds_movement", transfer.outflow_transaction.reload.kind
    assert_nil transfer.outflow_transaction.category_id

    assert_equal preview.changed, Transfer::SavingsKindReconciler.new.run.changed
    assert_empty Transfer::SavingsKindReconciler.new.run.changed
  end

  private
    def create_transfer(from:, to:, outflow_kind:, inflow_kind: "funds_movement", amount: 100)
      inflow = to.entries.create!(
        name: "Transfer in", amount: -amount, date: Date.current, currency: "USD",
        entryable: Transaction.new(kind: inflow_kind)
      )
      outflow = from.entries.create!(
        name: "Transfer out", amount: amount, date: Date.current, currency: "USD",
        entryable: Transaction.new(kind: outflow_kind)
      )
      Transfer.create!(inflow_transaction: inflow.transaction, outflow_transaction: outflow.transaction, status: "confirmed")
    end
end
