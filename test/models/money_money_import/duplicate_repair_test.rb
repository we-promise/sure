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

  test "the report says which mode it ran in" do
    dry = repair.call
    applied = repair(apply: true).call

    dry_report = MoneyMoneyImport::DuplicateRepair.report(dry, applied: false)
    applied_report = MoneyMoneyImport::DuplicateRepair.report(applied, applied: true)

    assert_match "DRY RUN", dry_report
    assert_no_match(/\AAPPLIED/, dry_report)
    assert_match(/\AAPPLIED/, applied_report)
    assert_no_match "DRY RUN", applied_report
  end

  test "rows the old import left without a source get one" do
    entry = booking(@twin, amount: 25, name: "Brot")
    entry.update!(import_id: @import.id)

    result = repair.call

    assert_equal 1, result.backfilled
    assert_nil entry.reload.source, "a dry run writes nothing"

    repair(apply: true).call

    assert_equal MoneyMoneyImport::ENTRY_SOURCE, entry.reload.source
  end

  # The 120 rows already sit in the database and are not re-imported, so the tag
  # has to be backfilled from the import's own report or it never appears.
  test "the bookings an earlier import could not match are tagged afterwards" do
    entry = booking(@twin, amount: 1, name: "B.O. Lorenzen", date: Date.new(2025, 6, 16))
    entry.update!(import_id: @import.id)
    @import.update!(summary: {
      "ambiguous_matches" => [ {
        "account" => "Savings", "date" => "2025-06-16", "amount" => "1.0",
        "name" => "B.O. Lorenzen", "candidates" => %w[2079013987 2079544883]
      } ]
    })

    result = repair.call

    assert_equal 1, result.tagged
    assert_empty entry.entryable.tags, "a dry run tags nothing"

    repair(apply: true).call

    tag = entry.entryable.tags.reload.sole
    assert_equal "import-match-failure-#{@import.id}", tag.name
    assert_equal %w[2079013987 2079544883],
      entry.entryable.reload.extra.dig("import_match_failure", "candidates")
  end

  test "a reported ambiguous booking that no longer exists is a warning, not a guess" do
    @import.update!(summary: {
      "ambiguous_matches" => [ {
        "account" => "Savings", "date" => "2025-06-16", "amount" => "1.0",
        "name" => "gone", "candidates" => []
      } ]
    })

    result = repair(apply: true).call

    assert_equal 0, result.tagged
    assert_equal 1, result.untagged_ambiguous
    assert(result.warnings.any? { |warning| warning.include?("gone") })
  end

  test "the repair is runnable as a script, not only as a rake task" do
    script = Rails.root.join("script/moneymoney_merge_duplicates")

    assert File.exist?(script), "the runbook names this path"
    assert File.executable?(script)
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

  test "a booking the keeper already has is removed from the twin, not duplicated" do
    booking(@twin, amount: 25, name: "Brot", date: Date.new(2026, 1, 2))
    booking(@keeper, amount: 25, name: "Brot", date: Date.new(2026, 1, 2), source: "bunq")

    result = repair(apply: true).call

    assert_equal 0, result.moved
    assert_equal 1, result.duplicates
    assert_equal 1, @keeper.entries.count
    assert_empty Entry.where(account_id: @twin.id),
      "the twin has to be emptied, or it can never be removed"
  end

  # A bank entry and the imported copy of the same booking: the bank owns it.
  test "the imported twin of a bank booking is removed" do
    booking(@keeper, amount: 25, name: "Brot", date: Date.new(2026, 1, 2), source: "bunq")
    imported = booking(@keeper, amount: 25, name: "Brot", date: Date.new(2026, 1, 2),
                       source: MoneyMoneyImport::ENTRY_SOURCE)
    imported.update!(import_id: @import.id)
    # A row from before this version carried no source at all.
    legacy = booking(@keeper, amount: 30, name: "Milch", date: Date.new(2026, 1, 3))
    legacy.update!(import_id: @import.id)
    booking(@keeper, amount: 30, name: "Milch", date: Date.new(2026, 1, 3), source: "bunq")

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
    assert_operator result.skipped, :>, 0, "a refusal is a skip, and it is counted"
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
