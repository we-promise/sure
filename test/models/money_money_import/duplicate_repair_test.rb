require "test_helper"

# The repair of what the first MoneyMoney import left in a live database: the
# disabled twin of a bank-synced account, and the bookings the bank had already
# delivered. It must never guess, never delete during a dry run, and never take
# the imported twin as the account that survives.
class MoneyMoneyImport::DuplicateRepairTest < ActiveSupport::TestCase
  IBAN = "NL58BUNQ2070945626".freeze

  setup do
    @family = families(:empty)
    @family.update!(currency: "EUR")
    @import = @family.imports.create!(type: "MoneyMoneyImport", status: "complete")
    # The bank-synced account: it owns the IBAN and the sync keeps writing here.
    @keeper = build_account("Sparkonto", notes: nil, import_id: nil)
    @provider = link_provider(@keeper, IBAN)
    # The twin the import created, named the way MoneyMoney names it.
    @twin = build_account("Savings", notes: "IBAN #{IBAN} · BIC BUNQNL2A", import_id: @import.id)
    @twin.disable!
  end

  test "a dry run reports the pair and writes nothing" do
    twin_entry = booking(@twin, amount: 25, name: "Brot")

    result = repair.call

    assert_equal 1, result.pairs.size
    assert_equal "Sparkonto", result.pairs.first[:keeper]
    assert_equal "Savings", result.pairs.first[:loser]
    assert_equal 1, result.pairs.first[:moved]
    assert_equal 0, result.moved - 1
    assert_equal @twin.id, twin_entry.reload.account_id, "a dry run must not move anything"
    assert_equal "disabled", @twin.reload.status
    assert_equal 0, result.disabled, "nothing was done, so nothing was reported as done"
  end

  test "applying moves the bookings onto the bank account and disables the twin" do
    booking(@twin, amount: 25, name: "Brot")

    result = repair(apply: true).call

    assert_equal 1, result.pairs.size
    assert_equal 1, @keeper.entries.where(entryable_type: "Transaction").count
    assert_empty Entry.where(account_id: @twin.id)
    assert_equal "disabled", @twin.reload.status
    # The cache is what the balance sheet's "current" reads.
    assert_equal BigDecimal("25"), @keeper.reload.balance
  end

  test "a booking the keeper already has is skipped, not duplicated" do
    booking(@twin, amount: 25, name: "Brot", date: Date.new(2026, 1, 2))
    booking(@keeper, amount: 25, name: "Brot", date: Date.new(2026, 1, 2), source: "Provider::Bunq")

    result = repair(apply: true).call

    assert_equal 0, result.moved
    assert_equal 1, result.skipped
    assert_equal 1, @keeper.entries.count
  end

  # A bank entry and the imported copy of the same booking: the bank owns it.
  test "the imported twin of a bank booking is removed" do
    booking(@keeper, amount: 25, name: "Brot", date: Date.new(2026, 1, 2), source: "Provider::Bunq")
    imported = booking(@keeper, amount: 25, name: "Brot", date: Date.new(2026, 1, 2),
                       source: MoneyMoneyImport::ENTRY_SOURCE)
    imported.update!(import_id: @import.id)
    # A row from before this version carried no source at all.
    legacy = booking(@keeper, amount: 30, name: "Milch", date: Date.new(2026, 1, 3))
    legacy.update!(import_id: @import.id)
    booking(@keeper, amount: 30, name: "Milch", date: Date.new(2026, 1, 3), source: "Provider::Bunq")

    result = repair.call

    assert_equal 2, result.collapsed, "both the tagged and the untagged import row are twins"
    assert Entry.exists?(imported.id), "a dry run deletes nothing"

    repair(apply: true).call

    assert_not Entry.exists?(imported.id)
    assert_not Entry.exists?(legacy.id)
    assert_equal 2, @keeper.entries.count, "the bank's own rows stay"
  end

  test "an ambiguous pair is reported, never merged" do
    second_keeper = build_account("Sparkonto alt", notes: nil, import_id: nil)
    link_provider(second_keeper, IBAN)

    result = repair(apply: true).call

    assert_empty result.pairs
    assert(result.warnings.any? { |warning| warning.include?(IBAN) })
  end

  test "an account the import did not create is never merged away" do
    @twin.update!(import_id: nil)

    result = repair(apply: true).call

    assert_empty result.pairs
    assert(result.warnings.any? { |warning| warning.include?("not created by an import") })
    assert_equal "disabled", @twin.reload.status
  end

  test "destroying a merged account needs apply and destroy, and an empty account" do
    booking(@twin, amount: 25, name: "Brot")

    applied = repair(apply: true).call
    assert_equal 0, applied.destroyed, "a merge disables, it does not delete"

    result = repair(apply: true, destroy: true).call

    assert_equal 1, result.destroyed
    assert_not Account.exists?(@twin.id)
    assert Account.exists?(@keeper.id)
  end

  private
    def repair(apply: false, destroy: false)
      MoneyMoneyImport::DuplicateRepair.new(family: @family, apply: apply, destroy: destroy)
    end

    def build_account(name, notes:, import_id:)
      @family.accounts.create!(
        name: name, currency: "EUR", balance: 0, notes: notes,
        import_id: import_id, accountable: Depository.new
      )
    end

    def link_provider(account, account_number)
      item = @family.bunq_items.create!(name: "bunq", api_key: "test_key")
      bunq_account = BunqAccount.create!(
        bunq_item: item, name: account.name, account_number: account_number, currency: "EUR"
      )
      bunq_account.ensure_account_provider!(account)
    end

    def booking(account, amount:, name:, date: Date.new(2026, 1, 2), source: nil)
      account.entries.create!(
        entryable: Transaction.new, date: date, amount: amount, currency: "EUR",
        name: name, source: source
      )
    end
end
