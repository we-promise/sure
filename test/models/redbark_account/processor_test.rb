# frozen_string_literal: true

require "test_helper"

class RedbarkAccount::ProcessorTest < ActiveSupport::TestCase
  # Sign-convention ground truth for the two providers Redbark ships in
  # production (see we-promise/sure#3747 and upstream comment 5920931841,
  # where the reporter confirms the literal `"plaid"` string):
  #
  #   fiskil (AU / CDR)   -> amount owed arrives NEGATIVE -> store as +amount
  #   plaid  (US / CA)    -> amount owed arrives POSITIVE -> store as-is
  #   unknown / blank     -> keep fiskil's negation convention + log each sync
  #
  # The processor only invokes the helper for CreditCard and Loan accountable
  # types. Depository and Investment balances are passed through unchanged.
  setup do
    @redbark_item = redbark_items(:one)
    @family = @redbark_item.family
    # Set explicitly, as the pre-fix tests did: `families.currency` defaults to
    # USD, so reading it from the fixture family would not give AUD.
    @currency = "AUD"
  end

  test "processor initializes with redbark_account" do
    processor = RedbarkAccount::Processor.new(@redbark_item.redbark_accounts.first)
    assert_not_nil processor
  end

  # [Control] Depository — non-liability type passes through regardless of provider.
  test "processor passes through Depository balance regardless of provider" do
    account, ra = link(Depository, provider: "plaid", balance: "15000")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("15000"), account.reload.balance

    account, ra = link(Depository, provider: "fiskil", balance: "15000")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("15000"), account.reload.balance
  end

  # [Control] Investment — non-liability type passes through regardless of
  # provider. Uses a negative balance as a discriminating value so it would be
  # caught if the processor were mutated to also flip Investment.
  test "processor passes through Investment balance regardless of provider" do
    account, ra = link(Investment, provider: "plaid", balance: "-10.00")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("-10.00"), account.reload.balance

    account, ra = link(Investment, provider: "fiskil", balance: "-10.00")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("-10.00"), account.reload.balance
  end

  # [Nil guard] A nil current_balance leaves the account untouched (existing
  # behaviour; must be preserved by the fix so a new Plaid-synced liability
  # account can't be clobbered to zero before its first successful balance
  # fetch).
  test "processor skips update when current_balance is nil" do
    account, ra = link(CreditCard, provider: "plaid", balance: nil)
    # A non-zero starting balance, so a write of 0 would show.
    account.update_columns(balance: 1234)

    assert_no_difference -> { account.entries.where(entryable_type: "Valuation").count } do
      RedbarkAccount::Processor.new(ra).process
    end
    assert_equal BigDecimal("1234"), account.reload.balance
  end

  test "processor skips processing when no linked account" do
    _, ra = link(Depository, provider: "fiskil", balance: "100")
    ra.account_provider.destroy
    ra.reload

    assert_nothing_raised { RedbarkAccount::Processor.new(ra).process }
  end

  # [Positive — Plaid] Plaid-sourced credit card: +19902.38 arrives as the
  # amount owed (Plaid convention). Stored as a positive amount.
  test "processor stores Plaid-sourced credit card balance as a positive amount owed" do
    card, ra = link(CreditCard, provider: "plaid", balance: "19902.38")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("19902.38"), card.reload.balance
  end

  # [Positive — Plaid-loan parity] The same Plaid passthrough applies to
  # Loan accounts (Plaid also documents loans the way it documents credit
  # cards; if Redbark ever routes a US loan through Plaid the correct
  # behaviour is to store it as a positive amount owed rather than flip it).
  test "processor stores Plaid-sourced loan balance as a positive amount owed" do
    loan, ra = link(Loan, provider: "plaid", balance: "5000.00")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("5000.00"), loan.reload.balance
  end

  # [Overpaid Plaid credit] An overpaid Plaid credit card arrives as a
  # NEGATIVE current_balance (credit balance for the cardholder). Stored as a
  # negative (a credit) — NOT abs()'d, which would flip the sign and misstate
  # it as a liability. This assertion kills the `balance = balance.abs` mutant:
  # abs would store 250.00 instead of -250.00.
  test "processor stores an overpaid Plaid credit card as a negative (credit), not abs()'d" do
    card, ra = link(CreditCard, provider: "plaid", balance: "-250.00")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("-250.00"), card.reload.balance
  end

  # [Self-heal] A manual correction to a Plaid card sticks through a
  # subsequent sync (each sync writes the provider value back). The bug in
  # #3747 re-applied the inversion on every sync, reverting the correction.
  test "manual correction on a Plaid credit card sticks through the next sync" do
    card, ra = link(CreditCard, provider: "plaid", balance: "549.51")
    RedbarkAccount::Processor.new(ra).process
    card.reload.update!(balance: BigDecimal("549.51"))
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("549.51"), card.reload.balance
  end

  # [Net worth] Syncing a card that owes X must reduce net worth by X (the
  # bug in #3747 moved it by +X, so it overstated the family's net worth by
  # 2X, exactly the amount the card was owing).
  test "syncing a Plaid card that owes X reduces net worth by X" do
    # Net worth is in the family currency. With the fixture family on USD and
    # no AUD->USD rate, the AUD card's balance only counts at 1:1, so measure
    # in the card's own currency rather than lean on that.
    @family.update!(currency: @currency)
    _, ra = link(CreditCard, provider: "plaid", balance: "19902.38")
    before = BalanceSheet.new(@family).net_worth
    RedbarkAccount::Processor.new(ra).process
    after = BalanceSheet.new(@family).net_worth
    assert_equal BigDecimal("-19902.38"), after - before
  end

  # [Control — CDR card] Fiskil credit card: -842.15 arrives as the amount
  # due (CDR convention). Stored as +842.15. This assertion catches a
  # "simply remove the CDR branch" mutant (QA minor note 2): the mutation
  # would store -842.15.
  test "processor negates a fiskil (CDR) credit card balance so the amount owed is stored positive" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-842.15")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("842.15"), card.reload.balance
  end

  # A sync carries the card's published purchase rate onto
  # a blank APR, so the processor must run the card details step.
  test "processor fills a blank credit card APR from this sync's account details" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-842.15")
    as_of = Date.new(2026, 11, 20)
    ra.update!(
      raw_account_details_payload: { "lendingRates" => [ { "rateType" => "PURCHASE", "rate" => "0.1999" } ] },
      account_details_fetched_at: as_of.in_time_zone
    )

    RedbarkAccount::Processor.new(ra.reload, as_of: as_of).process

    assert_equal BigDecimal("19.99"), card.reload.accountable.apr
  end

  test "a card details failure does not skip the sync broadcast" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-842.15")
    as_of = Date.new(2026, 11, 20)
    ra.update!(raw_account_details_payload: [ "unexpected" ], account_details_fetched_at: as_of.in_time_zone)
    Account.any_instance.expects(:broadcast_sync_complete).once

    assert_nothing_raised { RedbarkAccount::Processor.new(ra.reload, as_of: as_of).process }
    assert_nil card.reload.accountable.apr
  end

  # [Control — CDR loan] Fiskil home loan: -997672.00 stored as +997672.00.
  test "processor negates a fiskil (CDR) loan balance so the amount owed is stored positive" do
    loan, ra = link(Loan, provider: "fiskil", balance: "-997672.00")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("997672.00"), loan.reload.balance
  end

  # [Unknown provider] An unrecognised provider string keeps the CDR
  # convention and records exactly one DebugLogEntry so support can confirm
  # or correct the convention.
  test "unknown provider keeps CDR negation and records exactly one DebugLogEntry" do
    card, ra = link(CreditCard, provider: "akahu", balance: "-1000.00")
    # also clear any stray entries so the count assertion is meaningful
    DebugLogEntry.where(category: "redbark_sync").delete_all

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("1000.00"), card.reload.balance
    entries = DebugLogEntry.where(category: "redbark_sync")
    assert_equal 1, entries.count,
      "expected exactly one DebugLogEntry for an unrecognised provider, got #{entries.size}"
    entry = entries.first
    assert_includes entry.provider_key.to_s, "akahu"
    assert_match /unrecognised or blank provider/i, entry.message
    assert_equal card, entry.account
    assert_equal ra.account_provider, entry.account_provider
  end

  # [Unknown provider — blank] A blank/missing provider also records one
  # DebugLogEntry and keeps the CDR convention.
  test "blank provider keeps CDR negation and records exactly one DebugLogEntry" do
    card, ra = link(CreditCard, provider: nil, balance: "-999.99")
    DebugLogEntry.where(category: "redbark_sync").delete_all

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("999.99"), card.reload.balance
    assert_equal 1, DebugLogEntry.where(category: "redbark_sync").count
  end

  # [Known — fiskil] A fiskil-synced liability does NOT record any of the
  # new DebugLogEntries (we have high confidence in Fiskil's convention).
  test "fiskil provider does NOT record a DebugLogEntry for a liability" do
    _, ra = link(CreditCard, provider: "fiskil", balance: "-842.15")
    DebugLogEntry.where(category: "redbark_sync").delete_all
    RedbarkAccount::Processor.new(ra).process
    assert_equal 0, DebugLogEntry.where(category: "redbark_sync").count
  end

  # [Known — plaid] A plaid-synced liability does NOT record any of the new
  # DebugLogEntries (the reporter's own confirmation is the evidence).
  test "plaid provider does NOT record a DebugLogEntry for a liability" do
    _, ra = link(CreditCard, provider: "plaid", balance: "12345.67")
    DebugLogEntry.where(category: "redbark_sync").delete_all
    RedbarkAccount::Processor.new(ra).process
    assert_equal 0, DebugLogEntry.where(category: "redbark_sync").count
  end

  # A Fiskil card's limit is what it owes plus what it can still spend. CDR's
  # current balance includes pending charges, so the sum holds while one is
  # pending, and an overpaid card's credit counts against it.
  test "a Fiskil card's limit is the amount owed plus the available balance" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.90",
                    card_attributes: { available_credit: 1234 })

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("6000"), card.credit_card.reload.credit_limit
    assert_equal BigDecimal("1234"), card.credit_card.available_credit, "available_credit is not the limit's column"
  end

  test "a reading with a pending authorisation gives the same limit" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-633.10", available: "5366.90")

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("6000"), card.credit_card.reload.credit_limit
  end

  # Plaid's available balance excludes pending charges, so owed + available
  # falls short of the limit while one is pending.
  test "a Plaid card behind Redbark gets no limit from its balances" do
    card, ra = link(CreditCard, provider: "plaid", balance: "533.10", available: "5366.90",
                    card_attributes: { credit_limit: 6000 })

    assert_no_changes -> { [ card.credit_card.reload.credit_limit, card.credit_card.data_enrichments.count ] } do
      RedbarkAccount::Processor.new(ra).process
    end
  end

  test "a limit Redbark wrote on a card that is not Fiskil's is cleared" do
    [ "plaid", nil ].each do |provider|
      card, ra = link(CreditCard, provider: provider, balance: "533.10", available: "5366.90")
      card.credit_card.enrich_attribute(:credit_limit, BigDecimal("5900"), source: "redbark")

      RedbarkAccount::Processor.new(ra.reload).process

      assert_nil card.credit_card.reload.credit_limit, "provider #{provider.inspect}"
    end
  end

  # The column holds cents, so Redbark's value is recognised at that scale.
  test "a limit Redbark wrote from a sum finer than cents is cleared when the card leaves Fiskil" do
    synced, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.9034")
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("6000"), synced.credit_card.reload.credit_limit
    ra.update!(provider: "plaid", current_balance: BigDecimal("533.10"))
    RedbarkAccount::Processor.new(ra.reload).process
    assert_nil synced.credit_card.reload.credit_limit, "written by a Fiskil sync"

    unrounded, ra = link(CreditCard, provider: "plaid", balance: "533.10", available: "5466.9034")
    unrounded.credit_card.enrich_attribute(:credit_limit, BigDecimal("6000.0034"), source: "redbark")
    RedbarkAccount::Processor.new(ra.reload).process
    assert_nil unrounded.credit_card.reload.credit_limit, "recorded finer than cents"
  end

  test "a non-Fiskil card keeps a locked limit, or one Redbark did not write" do
    locked, ra = link(CreditCard, provider: "plaid", balance: "533.10", available: "5366.90")
    locked.credit_card.enrich_attribute(:credit_limit, BigDecimal("5900"), source: "redbark")
    locked.credit_card.lock_attr!(:credit_limit)
    RedbarkAccount::Processor.new(ra.reload).process
    assert_equal BigDecimal("5900"), locked.credit_card.reload.credit_limit

    # Redbark's value was replaced by another writer, unlocked.
    replaced, ra = link(CreditCard, provider: "plaid", balance: "533.10", available: "5366.90")
    replaced.credit_card.enrich_attribute(:credit_limit, BigDecimal("5900"), source: "redbark")
    replaced.credit_card.update!(credit_limit: 7000)
    RedbarkAccount::Processor.new(ra.reload).process
    assert_equal BigDecimal("7000"), replaced.credit_card.reload.credit_limit
  end

  test "an overpaid Fiskil card's credit counts against the limit" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "100", available: "6100")

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("6000"), card.credit_card.reload.credit_limit
  end

  # Over its limit, a card reports no available credit, so the sum would be
  # the debt rather than the limit.
  test "an over-limit Fiskil card with nothing available keeps its limit" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-6100", available: "0",
                    card_attributes: { credit_limit: 6000 })

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("6000"), card.credit_card.reload.credit_limit
  end

  # With nothing available, owed + 0 is the debt, which is the limit only
  # when the card happens to sit exactly at it. A frozen or over-limit card
  # reports 0 too, so no limit is written from it.
  test "a Fiskil card with nothing available writes no limit from the debt" do
    at_limit, ra = link(CreditCard, provider: "fiskil", balance: "-6000", available: "0")
    RedbarkAccount::Processor.new(ra).process
    assert_nil at_limit.credit_card.reload.credit_limit, "no limit stored, at the limit"

    over, ra = link(CreditCard, provider: "fiskil", balance: "-5300", available: "0")
    RedbarkAccount::Processor.new(ra).process
    assert_nil over.credit_card.reload.credit_limit, "no limit stored, over an unknown limit"

    frozen, ra = link(CreditCard, provider: "fiskil", balance: "-300", available: "0",
                      card_attributes: { credit_limit: 5000 })
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("5000"), frozen.credit_card.reload.credit_limit, "a frozen card keeps its limit"
  end

  test "an over-limit Fiskil card reporting negative available credit still sums to its limit" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-6100", available: "-100",
                    card_attributes: { credit_limit: 5000 })

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("6000"), card.credit_card.reload.credit_limit
  end

  test "every sync refreshes an unlocked limit" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.90",
                    card_attributes: { credit_limit: 5000 })

    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("6000"), card.credit_card.reload.credit_limit

    ra.update!(current_balance: BigDecimal("-533.10"), available_balance: BigDecimal("6466.90"))
    RedbarkAccount::Processor.new(ra.reload).process
    assert_equal BigDecimal("7000"), card.credit_card.reload.credit_limit
  end

  test "a sum finer than cents is stored and recorded as the same limit" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.9034")

    RedbarkAccount::Processor.new(ra).process

    enrichment = card.credit_card.data_enrichments.find_by!(attribute_name: "credit_limit", source: "redbark")
    assert_equal BigDecimal("6000.00"), card.credit_card.reload.credit_limit
    assert_equal BigDecimal("6000.00"), BigDecimal(enrichment.value.to_s)

    # An unchanged reading is not written again.
    CreditCard.any_instance.expects(:save).never
    RedbarkAccount::Processor.new(ra.reload).process
  end

  test "a limit the user set by hand is kept, and nothing is logged" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.90",
                    card_attributes: { credit_limit: 5000 })
    card.credit_card.lock_attr!(:credit_limit)

    assert_no_difference -> { DebugLogEntry.where(source: "RedbarkAccount::Processor").count } do
      RedbarkAccount::Processor.new(ra).process
    end

    assert_equal BigDecimal("5000"), card.credit_card.reload.credit_limit
  end

  test "no limit is written without both balances, or when the sum is not positive" do
    no_available, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: nil,
                            card_attributes: { credit_limit: 5000 })
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("5000"), no_available.credit_card.reload.credit_limit

    no_current, ra = link(CreditCard, provider: "fiskil", balance: nil, available: "5466.90",
                          card_attributes: { credit_limit: 5000 })
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("5000"), no_current.credit_card.reload.credit_limit

    zero, ra = link(CreditCard, provider: "fiskil", balance: "0", available: "0",
                    card_attributes: { credit_limit: 5000 })
    RedbarkAccount::Processor.new(ra).process
    assert_equal BigDecimal("5000"), zero.credit_card.reload.credit_limit
  end

  test "only a credit card gets a limit from the available balance" do
    loan, ra = link(Loan, provider: "fiskil", balance: "-5000", available: "1000")
    assert_no_changes -> { loan.loan.reload.attributes.except("updated_at") } do
      RedbarkAccount::Processor.new(ra).process
    end

    depository, ra = link(Depository, provider: "fiskil", balance: "250", available: "300")
    assert_no_changes -> { depository.depository.reload.attributes.except("updated_at") } do
      RedbarkAccount::Processor.new(ra).process
    end
  end

  test "an account whose card record is missing syncs without a limit" do
    { "fiskil" => BigDecimal("533.10"), "plaid" => BigDecimal("-533.10") }.each do |provider, stored_balance|
      account, ra = link(CreditCard, provider: provider, balance: "-533.10", available: "5466.90")
      CreditCard.where(id: account.accountable_id).delete_all
      ra.reload

      assert_changes -> { account.reload.balance }, from: 0, to: stored_balance do
        RedbarkAccount::Processor.new(ra).process
      end
    end
  end

  test "a card whose provider is blank or unrecognised gets no limit" do
    [ nil, "basiq" ].each do |provider|
      card, ra = link(CreditCard, provider: provider, balance: "-533.10", available: "5466.90")
      DebugLogEntry.where(category: "redbark_sync").delete_all

      RedbarkAccount::Processor.new(ra).process

      assert_nil card.credit_card.reload.credit_limit, "provider #{provider.inspect}"
      assert_equal 1, DebugLogEntry.where(category: "redbark_sync").count, "only the balance normalisation entry"
    end
  end

  test "a limit that fails to save is reported once, as a warning" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.90",
                    card_attributes: { credit_limit: 5000 })
    # The database refuses an invalid convention, so the failing validation is
    # simulated at the reader it checks.
    CreditCard.any_instance.stubs(:day_count_convention).returns("thirty_360")

    assert_difference -> { DebugLogEntry.where(source: "RedbarkAccount::Processor", level: "warn").count }, 1 do
      RedbarkAccount::Processor.new(ra).process
      RedbarkAccount::Processor.new(ra.reload).process
    end

    assert_equal BigDecimal("5000"), card.credit_card.reload.credit_limit
    entry = DebugLogEntry.where(source: "RedbarkAccount::Processor", level: "warn").last
    assert_equal ra.redbark_item.family, entry.family
    assert_equal ra.account_provider, entry.account_provider
    assert_equal ra.id, entry.metadata["redbark_account_id"]
    assert_equal BigDecimal("6000"), BigDecimal(entry.metadata["credit_limit"].to_s)
    assert_includes entry.metadata["errors"].join, "Day count convention"
  end

  test "a refused limit leaves the card in memory as it was saved" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.90",
                    card_attributes: { credit_limit: 5000 })
    CreditCard.any_instance.stubs(:day_count_convention).returns("thirty_360")
    # The sync reloads the Redbark account, so the processor's own account
    # object is pinned to inspect the card it wrote to.
    account = Account.find(card.id)
    ra.stubs(:current_account).returns(account)

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("5000"), account.accountable.credit_limit
    assert_not account.accountable.credit_limit_changed?
    assert_empty account.accountable.errors
  end

  test "nothing is logged when no save of the limit was attempted" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.90",
                    card_attributes: { credit_limit: 5000 })
    card.credit_card.lock_attr!(:credit_limit)
    account = Account.find(card.id)
    ra.stubs(:current_account).returns(account)
    # A step just before the limit leaves an error on the card.
    earlier_step = Object.new
    earlier_step.define_singleton_method(:process) { account.accountable.errors.add(:base, "left by an earlier step") }
    RedbarkAccount::CreditCardDetailsProcessor.stubs(:new).returns(earlier_step)

    assert_no_difference -> { DebugLogEntry.where(source: "RedbarkAccount::Processor").count } do
      RedbarkAccount::Processor.new(ra).process
    end
  end

  test "an error writing the limit leaves the sync's transactions imported" do
    card, ra = link(CreditCard, provider: "fiskil", balance: "-533.10", available: "5466.90")
    ra.update!(raw_transactions_payload: [
      { "id" => "tx_limit_001", "accountId" => ra.redbark_account_id, "status" => "posted",
        "date" => Date.current.to_s, "description" => "COFFEE", "amount" => "-4.50", "direction" => "debit" }
    ])
    CreditCard.any_instance.stubs(:enrich_attribute).raises(ActiveRecord::Deadlocked)

    assert_raises(ActiveRecord::Deadlocked) { RedbarkAccount::Processor.new(ra.reload).process }
    assert card.entries.exists?(external_id: "redbark_tx_limit_001", source: "redbark")

    # Through the item, the raise is caught per account and the entries stay.
    card.entries.destroy_all
    result = ra.redbark_item.process_accounts.find { |r| r[:redbark_account_id] == ra.id }
    assert_equal false, result[:success]
    assert card.entries.exists?(external_id: "redbark_tx_limit_001", source: "redbark")
  end

  test "transactions processor creates entries from raw payload" do
    account, ra = link(Depository, provider: "fiskil", balance: "100")
    ra.update!(raw_transactions_payload: [
      {
        "id" => "tx_001",
        "accountId" => ra.redbark_account_id,
        "status" => "posted",
        "date" => Date.current.to_s,
        "description" => "COFFEE SHOP SYDNEY",
        "amount" => "-4.50",
        "direction" => "debit",
        "merchantName" => "Coffee Shop"
      }
    ])
    result = RedbarkAccount::Transactions::Processor.new(ra).process
    assert result[:success]
    assert_equal 1, result[:imported]
    entry = account.entries.find_by(external_id: "redbark_tx_001", source: "redbark")
    assert_not_nil entry
    assert_equal 4.50, entry.amount.to_f
    assert_equal "Coffee Shop", entry.name
    assert_equal "AUD", entry.currency
  end

  test "transactions processor stores pending flag in extra metadata" do
    account, ra = link(Depository, provider: "fiskil", balance: "100")
    ra.update!(raw_transactions_payload: [
      {
        "id" => "tx_002",
        "status" => "pending",
        "date" => Date.current.to_s,
        "description" => "PENDING PURCHASE",
        "amount" => "-10.00",
        "direction" => "debit"
      }
    ])

    RedbarkAccount::Transactions::Processor.new(ra).process

    entry = account.entries.find_by(external_id: "redbark_tx_002", source: "redbark")
    assert_not_nil entry
    assert_equal true, entry.entryable.extra.dig("redbark", "pending")
  end

  test "transactions processor handles missing transaction id gracefully" do
    _, ra = link(Depository, provider: "fiskil", balance: "100")
    ra.update!(raw_transactions_payload: [
      { "id" => nil, "amount" => "-50.00", "date" => Date.current.to_s }
    ])

    result = RedbarkAccount::Transactions::Processor.new(ra).process

    assert result[:success]
    assert_equal 1, result[:skipped]
    assert_equal 0, result[:failed]
  end

  test "transactions processor applies the matched Sure category" do
    @family.categories.bootstrap!
    account, ra = link(Depository, provider: "fiskil", balance: "100")

    ra.update!(raw_transactions_payload: [
      {
        "id" => "tx_cat_1",
        "status" => "posted",
        "date" => Date.current.to_s,
        "description" => "WOOLWORTHS SYDNEY",
        "amount" => "-45.00",
        "direction" => "debit",
        "merchantName" => "Woolworths",
        "category" => "FOOD_AND_DRINK"
      }
    ])

    RedbarkAccount::Transactions::Processor.new(ra).process

    entry = account.entries.find_by(external_id: "redbark_tx_cat_1", source: "redbark")
    assert_equal "Food & Drink", entry.transaction.category&.name
  end

  test "transactions processor falls back to merchant_category_code when category is unmapped" do
    @family.categories.bootstrap!
    account, ra = link(Depository, provider: "fiskil", balance: "100")

    ra.update!(raw_transactions_payload: [
      {
        "id" => "tx_cat_mcc",
        "status" => "posted",
        "date" => Date.current.to_s,
        "description" => "WOOLWORTHS SYDNEY",
        "amount" => "-45.00",
        "direction" => "debit",
        "merchantName" => "Woolworths",
        "category" => "MERCHANDISE", # intentionally unmapped by category code alone
        "merchantCategoryCode" => "5411" # supermarkets -> Groceries
      }
    ])

    RedbarkAccount::Transactions::Processor.new(ra).process

    entry = account.entries.find_by(external_id: "redbark_tx_cat_mcc", source: "redbark")
    assert_equal "Groceries", entry.transaction.category&.name
  end

  # The PR claims a category the user set or locked survives a re-import. enrich_attribute
  # respects locked_attributes, so a re-sync of the same transaction must leave it alone.
  test "transactions processor does not overwrite a locked category on re-import" do
    @family.categories.bootstrap!
    account, ra = link(Depository, provider: "fiskil", balance: "100")

    payload = [
      {
        "id" => "tx_cat_locked",
        "status" => "posted",
        "date" => Date.current.to_s,
        "description" => "WOOLWORTHS SYDNEY",
        "amount" => "-45.00",
        "direction" => "debit",
        "merchant" => "Woolworths",
        "category" => "FOOD_AND_DRINK"
      }
    ]

    ra.update!(raw_transactions_payload: payload)
    RedbarkAccount::Transactions::Processor.new(ra).process

    entry = account.entries.find_by(external_id: "redbark_tx_cat_locked", source: "redbark")
    chosen = @family.categories.find_by(name: "Entertainment")
    entry.transaction.update!(category: chosen)
    entry.transaction.lock_attr!(:category_id)

    ra.update!(raw_transactions_payload: payload)
    RedbarkAccount::Transactions::Processor.new(ra).process

    assert_equal "Entertainment", entry.transaction.reload.category&.name,
      "a locked category must survive a Redbark re-import"
  end

  test "transactions processor skips category matching when the account has the matcher switched off" do
    @family.categories.bootstrap!
    account, ra = link(Depository, provider: "fiskil", balance: "100")
    account.update!(enable_category_matcher: false)

    ra.update!(raw_transactions_payload: [
      {
        "id" => "tx_cat_2",
        "status" => "posted",
        "date" => Date.current.to_s,
        "description" => "WOOLWORTHS SYDNEY",
        "amount" => "-45.00",
        "direction" => "debit",
        "merchantName" => "Woolworths",
        "category" => "FOOD_AND_DRINK"
      }
    ])

    RedbarkAccount::Transactions::Processor.new(ra).process

    entry = account.entries.find_by(external_id: "redbark_tx_cat_2", source: "redbark")
    assert_nil entry.transaction.category_id
    # Still imported, still carries the raw category - only the auto-category is withheld.
    assert_equal "FOOD_AND_DRINK", entry.transaction.extra.dig("redbark", "category")
  end

  test "transactions processor returns empty result when no transactions" do
    _, ra = link(Depository, provider: "fiskil", balance: "100")
    ra.update!(raw_transactions_payload: [])

    result = RedbarkAccount::Transactions::Processor.new(ra).process

    assert result[:success]
    assert_equal 0, result[:total]
  end

  test "partial transaction import still records the provider reading without reusing the old anchor" do
    Account.any_instance.stubs(:sync_later)
    account, ra = link(Depository, provider: "fiskil", balance: "600")
    day_one = Date.current - 1.day
    ra.update!(raw_transactions_payload: [ { "id" => "tx_partial", "amount" => "-400.00", "date" => Date.current.to_s } ])

    travel_to day_one do
      account.entries.create!(
        date: day_one,
        name: "Late outflow",
        amount: 400,
        currency: @currency,
        entryable: Transaction.new
      )
      account.set_current_balance(1000, schedule_sync: false)
    end

    RedbarkAccount::Transactions::Processor.any_instance.stubs(:process).returns(
      { success: false, total: 1, imported: 0, skipped: 0, failed: 1, errors: [] }
    )

    RedbarkAccount::Processor.new(ra).process

    assert_equal BigDecimal("600"), account.reload.balance
    anchors = account.valuations.current_anchor
    assert_equal 1, anchors.count
    assert_equal BigDecimal("600"), anchors.first.entry.amount
    assert_equal Date.current, anchors.first.entry.date

    preserved = account.valuations.reconciliation.first
    assert_not_nil preserved
    assert_equal BigDecimal("1000"), preserved.entry.amount
    assert_equal day_one, preserved.entry.date
  end


  # The kit creates an account with a zero opening anchor two years back,
  # before any history arrives. A longer first import must not leave that
  # anchor inside the imported period.
  test "a first import older than the default anchor keeps its balance through the anchor date" do
    deposit_date = 3.years.ago.to_date
    account, ra = link_through_kit(balance: "100")
    ra.update!(raw_transactions_payload: [ { id: "deposit_1", date: deposit_date.iso8601, amount: "100.00", description: "Deposit", status: "posted" } ])

    RedbarkAccount::Processor.new(ra.reload).process
    Balance::Materializer.new(account.reload, strategy: :reverse).materialize_balances

    balance_on = ->(date) { account.balances.find_by!(currency: @currency, date: date).balance }
    assert_operator account.opening_anchor_date, :<, deposit_date
    assert_equal 100, balance_on.call(30.months.ago.to_date)
    assert_equal 100, balance_on.call(Date.current)
  end

  test "an opening balance the user entered stays where it is" do
    anchor_date = 2.years.ago.to_date
    account, ra = link(Depository, provider: "fiskil", balance: "100")
    assert Account::OpeningBalanceManager.new(account).set_opening_balance(balance: 40, date: anchor_date).success?
    ra.update!(raw_transactions_payload: [ { id: "deposit_1", date: 3.years.ago.to_date.iso8601, amount: "100.00", description: "Deposit", status: "posted" } ])

    RedbarkAccount::Processor.new(ra.reload).process

    account.reload
    assert_equal anchor_date, account.opening_anchor_date
    assert_equal 40, account.opening_anchor_balance
  end

  private

    def link(accountable_class, provider:, balance:, available: nil, card_attributes: {})
      account = @family.accounts.create!(
        name: "Test #{accountable_class.name} (#{provider.inspect}) #{SecureRandom.hex(3)}",
        balance: 0,
        currency: @currency,
        accountable: accountable_class.new(card_attributes)
      )
      redbark_account = @redbark_item.redbark_accounts.create!(
        redbark_account_id: "rb_test_#{SecureRandom.hex(4)}",
        name: account.name,
        currency: @currency,
        provider: provider,
        account_type: accountable_class.name.underscore,
        current_balance: balance.nil? ? nil : BigDecimal(balance),
        available_balance: available.nil? ? nil : BigDecimal(available)
      )
      redbark_account.ensure_account_provider!(account)
      redbark_account.reload
      [ account, redbark_account ]
    end

    # As ProviderItem::AccountFlow links a new account: created and anchored
    # before the first balance arrives.
    def link_through_kit(balance:)
      account = Account.create_and_sync(
        { family: @family, name: "Kit Saver #{SecureRandom.hex(3)}", balance: 0, currency: @currency, accountable_type: "Depository", accountable_attributes: {} },
        skip_initial_sync: true
      )
      redbark_account = @redbark_item.redbark_accounts.create!(
        redbark_account_id: "rb_kit_#{SecureRandom.hex(4)}", name: account.name, currency: @currency,
        provider: "fiskil", account_type: "depository", current_balance: BigDecimal(balance)
      )
      AccountProvider.create!(account: account, provider: redbark_account)
      [ account, redbark_account.reload ]
    end
end
