require "test_helper"

# Each test here demonstrates one rule of the classifier's contract, which is
# stated in full at the top of Portfolio::FlowClassifier: what counts as
# income, fee, internal movement or external flow, how scope decides a
# transfer, and what a caller must do with the answer. One test per rule, so a
# rule that loses its evidence loses a named test with it.
class Portfolio::FlowClassifierTest < ActiveSupport::TestCase
  include PortfolioFlowTestHelper

  setup do
    @family = families(:empty)
    @brokerage = create_portfolio_account(@family, name: "Brokerage")
    @ira = create_portfolio_account(@family, name: "IRA")
    @checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    @family_scope = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ])
    @brokerage_scope = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id ])
    @strict_family_scope = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], strict_leg_pairing: true)
    @strict_brokerage_scope = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id ], strict_leg_pairing: true)
  end

  test "a Dividend income trade is income" do
    entry = create_income_trade(account: @brokerage, label: "Dividend", amount: 50)

    assert_equal :income, @family_scope.classify(entry)
    assert_equal :income, @brokerage_scope.classify(entry)
  end

  test "a Dividend transaction carrying the security id in extra is income" do
    flat = create_income_transaction(account: @brokerage, label: "Dividend", amount: 12.5, extra_shape: :flat)
    nested = create_income_transaction(account: @brokerage, label: "Dividend", amount: 7, extra_shape: :nested)
    bare = create_income_transaction(account: @brokerage, label: "Dividend", amount: 3, extra_shape: :none)

    assert_equal :income, @family_scope.classify(flat)
    assert_equal :income, @family_scope.classify(nested)
    assert_equal :income, @family_scope.classify(bare)
  end

  test "a Plaid-shaped zero-amount Dividend trade is income" do
    entry = create_plaid_dividend_trade(account: @brokerage)

    assert_equal 0, entry.amount
    assert_equal :income, @family_scope.classify(entry),
      "the cash is invisible (amount 0) but the entry is still income, not a deposit"
  end

  test "Interest is income whether stored as a trade or a transaction" do
    trade = create_income_trade(account: @brokerage, label: "Interest", amount: 4)
    transaction = create_income_transaction(account: @brokerage, label: "Interest", amount: 4, extra_shape: :none)

    assert_equal :income, @family_scope.classify(trade)
    assert_equal :income, @family_scope.classify(transaction)
  end

  test "a Fee label is a fee whether stored as a trade or a transaction" do
    trade = create_portfolio_trade(account: @brokerage, qty: 0, price: 0, fee: 0, label: "Fee")
    trade.update!(amount: 9.95)
    transaction = create_labelled_transaction(account: @brokerage, label: "Fee", amount: 1.5)

    assert_equal :fee, @family_scope.classify(trade)
    assert_equal :fee, @family_scope.classify(transaction)
  end

  # Income and fee are decided by the label alone; the amount keeps its sign,
  # so a caller summing signed amounts per class nets a reversal correctly.
  test "income and fee are decided by label, not by the sign of the amount" do
    interest_charge = create_labelled_transaction(account: @brokerage, label: "Interest", amount: 7.5)
    fee_rebate = create_labelled_transaction(account: @brokerage, label: "Fee", amount: -2)
    interest_trade_charge = create_income_trade(account: @brokerage, label: "Interest", amount: 4)
    interest_trade_charge.update_columns(amount: 4)

    assert interest_charge.amount.positive?, "precondition: money out, as a margin-interest charge"
    assert fee_rebate.amount.negative?, "precondition: money in, as a fee rebate"
    assert interest_trade_charge.reload.amount.positive?, "precondition: money out on a trade"

    sql = @family_scope.classify_ids([ interest_charge.id, fee_rebate.id, interest_trade_charge.id ])

    [ interest_charge, interest_trade_charge ].each do |entry|
      assert_equal :income, @family_scope.classify(entry)
      assert_equal :income, sql[entry.id]
    end
    assert_equal :fee, @family_scope.classify(fee_rebate)
    assert_equal :fee, sql[fee_rebate.id]
  end

  test "the fee leg of a linked transfer is a fee" do
    transfer = create_linked_transfer(family: @family, from: @checking, to: @brokerage, amount: 500, source_fee_amount: 2)
    fee_entry = transfer.fee_transactions.first.entry

    assert_equal "standard", fee_entry.entryable.kind
    assert_nil fee_entry.entryable.investment_activity_label
    assert_equal :fee, Portfolio::FlowClassifier.new(scope_account_ids: [ @checking.id ]).classify(fee_entry)
  end

  test "Buy, Sell and Reinvestment trades are internal" do
    buy = create_portfolio_trade(account: @brokerage, qty: 10, price: 100)
    sell = create_portfolio_trade(account: @brokerage, qty: -4, price: 110)
    reinvestment = create_portfolio_trade(account: @brokerage, qty: 1, price: 50, label: "Reinvestment")

    assert_equal :internal, @family_scope.classify(buy)
    assert_equal :internal, @family_scope.classify(sell)
    assert_equal :internal, @family_scope.classify(reinvestment),
      "reinvested dividends are only income when a separate Dividend entry records them"
    assert_equal :internal, @brokerage_scope.classify(buy)
  end

  test "Sweep In, Sweep Out and Exchange are internal at both scopes" do
    [ "Sweep In", "Sweep Out", "Exchange" ].each do |label|
      trade = create_portfolio_trade(account: @brokerage, qty: 5, price: 1, label: label)
      transaction = create_labelled_transaction(account: @brokerage, label: label, amount: -5)

      assert_equal :internal, @family_scope.classify(trade), "#{label} trade"
      assert_equal :internal, @brokerage_scope.classify(transaction), "#{label} transaction"
    end
  end

  test "Contribution and Withdrawal labels are external in the direction of the money" do
    deposit = create_labelled_transaction(account: @brokerage, label: "Contribution", amount: -1000)
    withdrawal = create_labelled_transaction(account: @brokerage, label: "Withdrawal", amount: 250)
    # Kraken's ledger writes these with kind funds_movement and no Transfer
    # row; the label still decides.
    kraken_deposit = create_labelled_transaction(account: @brokerage, label: "Contribution", amount: -300, kind: "funds_movement")

    assert_equal :external_inflow, @family_scope.classify(deposit)
    assert_equal :external_outflow, @family_scope.classify(withdrawal)
    assert_equal :external_inflow, @family_scope.classify(kraken_deposit)
  end

  test "a linked transfer is internal at family scope and external at account scope" do
    transfer = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 400)
    outflow = transfer.outflow_transaction.entry
    inflow = transfer.inflow_transaction.entry

    assert_equal "funds_movement", transfer.outflow_transaction.kind

    assert_equal :internal, @family_scope.classify(outflow)
    assert_equal :internal, @family_scope.classify(inflow)

    assert_equal :external_outflow, @brokerage_scope.classify(outflow)
    assert_equal :external_inflow, Portfolio::FlowClassifier.new(scope_account_ids: [ @ira.id ]).classify(inflow)
  end

  # A provider that labels both legs of a real transfer used to outrank the
  # transfer itself, so money moved between two accounts inside the scope read
  # as money leaving the portfolio and arriving from outside it -- twice over,
  # once on each leg.
  # Transfer validates each leg as unique, but only the pair is a unique index,
  # so insert_all or two racing matchers can link one leg to two transfers.
  # sql_joins promises one row per entry, which every SUM embedding it relies
  # on, so it reads one transfer: of two on the leg's sign side, the earliest.
  test "sql_joins gives one row per entry when a leg belongs to two transfers" do
    transfer = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 400)
    outflow = transfer.outflow_transaction.entry
    stray_inflow = create_labelled_transaction(account: @checking, label: nil, amount: -400)
    Transfer.insert_all([ {
      inflow_transaction_id: stray_inflow.entryable_id,
      outflow_transaction_id: transfer.outflow_transaction_id,
      amount: 400, status: "confirmed",
      created_at: transfer.created_at + 1.minute, updated_at: transfer.created_at + 1.minute
    } ])

    assert_equal 2, Transfer.where(outflow_transaction_id: transfer.outflow_transaction_id).count
    assert_equal 1, Entry.where(id: outflow.id).joins(@family_scope.sql_joins).count,
                 "one row per entry, whatever the transfers table holds"
    assert_equal({ outflow.id => :internal }, @family_scope.classify_ids([ outflow.id ]),
                 "the earliest transfer, to the IRA, is the one read")
  end

  # The same corruption can make one transaction the outflow of one transfer
  # and the inflow of another. Both forms prefer the side the amount's sign
  # allows -- here the inflow, as the amount is negative -- before the
  # earliest; otherwise the two forms could read different transfers.
  test "sql_joins reads the transfer a leg is the inflow of, as classify does" do
    transfer = create_linked_transfer(family: @family, from: @ira, to: @brokerage, amount: 400)
    inflow = transfer.inflow_transaction.entry
    stray = create_labelled_transaction(account: @checking, label: nil, amount: -400)
    Transfer.insert_all([ {
      inflow_transaction_id: stray.entryable_id,
      outflow_transaction_id: transfer.inflow_transaction_id,
      amount: 400, status: "confirmed",
      created_at: transfer.created_at - 1.minute, updated_at: transfer.created_at - 1.minute
    } ])

    assert_equal 1, Transfer.where(outflow_transaction_id: transfer.inflow_transaction_id).count,
                 "precondition: the inflow leg is also the outflow of an earlier transfer, out of scope"
    assert_equal :internal, @family_scope.classify(inflow)
    assert_equal({ inflow.id => :internal }, @family_scope.classify_ids([ inflow.id ]),
                 "the transfer the leg is the inflow of, from the IRA, is the one read")
  end

  # Of two transfers on a leg's sign side, both forms read the earliest. The
  # stray one here is inserted second but dated first, so a lookup that takes
  # whichever row the index returns reads the IRA transfer instead.
  test "classify reads the earliest of two transfers a leg is the inflow of, as sql_joins does" do
    transfer = create_linked_transfer(family: @family, from: @ira, to: @brokerage, amount: 400)
    inflow = transfer.inflow_transaction.entry
    stray_outflow = create_labelled_transaction(account: @checking, label: nil, amount: 400)
    Transfer.insert_all([ {
      inflow_transaction_id: transfer.inflow_transaction_id,
      outflow_transaction_id: stray_outflow.entryable_id,
      amount: 400, status: "confirmed",
      created_at: transfer.created_at - 1.minute, updated_at: transfer.created_at - 1.minute
    } ])

    assert_equal 2, Transfer.where(inflow_transaction_id: transfer.inflow_transaction_id).count,
                 "precondition: the inflow leg is the inflow of two transfers"
    assert_equal({ inflow.id => :external_inflow }, @family_scope.classify_ids([ inflow.id ]),
                 "the earlier transfer, from Checking outside the scope, is the one read")
    assert_equal :external_inflow, @family_scope.classify(inflow.reload)
  end

  test "classify reads the earliest of two transfers a leg is the outflow of, as sql_joins does" do
    transfer = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 400)
    outflow = transfer.outflow_transaction.entry
    stray_inflow = create_labelled_transaction(account: @checking, label: nil, amount: -400)
    Transfer.insert_all([ {
      inflow_transaction_id: stray_inflow.entryable_id,
      outflow_transaction_id: transfer.outflow_transaction_id,
      amount: 400, status: "confirmed",
      created_at: transfer.created_at - 1.minute, updated_at: transfer.created_at - 1.minute
    } ])

    assert_equal 2, Transfer.where(outflow_transaction_id: transfer.outflow_transaction_id).count,
                 "precondition: the outflow leg is the outflow of two transfers"
    assert_equal({ outflow.id => :external_outflow }, @family_scope.classify_ids([ outflow.id ]),
                 "the earlier transfer, to Checking outside the scope, is the one read")
    assert_equal :external_outflow, @family_scope.classify(outflow.reload)
  end

  test "a Contribution or Withdrawal label does not outrank a linked transfer in scope" do
    transfer = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 100)
    transfer.outflow_transaction.update!(investment_activity_label: "Withdrawal")
    transfer.inflow_transaction.update!(investment_activity_label: "Contribution")
    outflow = transfer.outflow_transaction.entry.reload
    inflow = transfer.inflow_transaction.entry.reload

    assert_equal :internal, @family_scope.classify(outflow)
    assert_equal :internal, @family_scope.classify(inflow)

    by_sql = @family_scope.classify_ids([ outflow.id, inflow.id ])
    assert_equal :internal, by_sql[outflow.id]
    assert_equal :internal, by_sql[inflow.id]

    # The label still decides when the other leg is outside the scope, which is
    # what makes this a precedence fix rather than a label the classifier stopped
    # reading.
    assert_equal :external_outflow, @brokerage_scope.classify(outflow)
    assert_equal :external_outflow, @brokerage_scope.classify_ids([ outflow.id ])[outflow.id]
  end

  test "a pending transfer suggestion links nothing until it is confirmed" do
    outflow = create_labelled_transaction(account: @brokerage, label: "Withdrawal", amount: 40)
    inflow = create_labelled_transaction(account: @ira, label: "Contribution", amount: -40)
    transfer = Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable)
    assert transfer.pending?

    assert_equal :external_outflow, @family_scope.classify(outflow.reload)
    assert_equal :external_inflow, @family_scope.classify(inflow.reload)
    by_sql = @family_scope.classify_ids([ outflow.id, inflow.id ])
    assert_equal :external_outflow, by_sql[outflow.id]
    assert_equal :external_inflow, by_sql[inflow.id]

    transfer.confirm!

    assert_equal :internal, @family_scope.classify(outflow.reload)
    assert_equal :internal, @family_scope.classify_ids([ outflow.id ])[outflow.id]
  end

  # Transfer checks the signs only when it is saved. A leg whose amount
  # changes sign afterwards (a provider re-sync writes the amount again) can
  # become another transfer's leg on the other side, and the transfers join
  # would then match both. Each form takes the transfer on the side the
  # leg's sign allows: the inflow while it is negative, the outflow while it
  # is positive.
  test "a transaction on two transfers is linked on the side its sign allows" do
    first = create_linked_transfer(family: @family, from: @checking, to: @brokerage, amount: 100)
    leg = first.inflow_transaction.entry
    leg.update!(amount: 100)
    ira_leg = create_labelled_transaction(account: @ira, label: nil, amount: -100, kind: "funds_movement")
    Transfer.create!(outflow_transaction: leg.entryable, inflow_transaction: ira_leg.entryable, status: "confirmed")

    assert_equal [ first.id ], Transfer.where(inflow_transaction_id: leg.entryable_id).pluck(:id), "precondition: still the first transfer's inflow"
    assert_equal :internal, @family_scope.classify(leg.reload)
    assert_equal({ leg.id => :internal }, @family_scope.classify_ids([ leg.id ]))
    assert_equal 1, Entry.where(id: leg.id).joins(@family_scope.sql_joins).count, "one row per entry"
  end

  # The sign only chooses between transfers. With no transfer on the side a
  # flipped leg's sign allows, its own transfer still links it, in both forms.
  test "a transfer leg whose sign changed keeps its link when it has no other transfer" do
    transfer = create_linked_transfer(family: @family, from: @ira, to: @brokerage, amount: 200)
    inflow = transfer.inflow_transaction.entry
    outflow = transfer.outflow_transaction.entry
    inflow.update!(amount: 200)

    assert_equal :internal, @family_scope.classify(inflow.reload)
    assert_equal({ inflow.id => :internal, outflow.id => :internal }, @family_scope.classify_ids([ inflow.id, outflow.id ]))

    outflow.update!(amount: -200)

    assert_equal :internal, @family_scope.classify(outflow.reload)
    assert_equal({ inflow.id => :internal, outflow.id => :internal }, @family_scope.classify_ids([ inflow.id, outflow.id ]))
    # Each leg's counterpart still decides: from the brokerage alone, the IRA is outside.
    assert_equal :external_outflow, @brokerage_scope.classify(inflow.reload)
    assert_equal({ inflow.id => :external_outflow }, @brokerage_scope.classify_ids([ inflow.id ]))
  end

  # Rows written around Transfer's validations can put one transaction on
  # several transfers. The other side is read only when the sign's side has
  # no transfer, so extra transfers there do not multiply the entry's row,
  # and a pending transfer on a side never hides a confirmed one there.
  test "extra transfers written around the validations do not change a transaction's link" do
    first = create_linked_transfer(family: @family, from: @checking, to: @brokerage, amount: 100)
    leg = first.inflow_transaction.entry
    ira_leg = create_labelled_transaction(account: @ira, label: nil, amount: -100, kind: "funds_movement")
    savings = @family.accounts.create!(name: "Savings", balance: 5000, currency: "USD", accountable: Depository.new)
    savings_leg = create_labelled_transaction(account: savings, label: nil, amount: -100, kind: "funds_movement")
    now = Time.current
    Transfer.insert_all([ ira_leg, savings_leg ].map { |inflow| { inflow_transaction_id: inflow.entryable_id, outflow_transaction_id: leg.entryable_id, status: "confirmed", created_at: now, updated_at: now } })

    assert_equal 1, Entry.where(id: leg.id).joins(@family_scope.sql_joins).count, "one row per entry"
    assert_equal :external_inflow, @family_scope.classify(leg.reload)
    assert_equal({ leg.id => :external_inflow }, @family_scope.classify_ids([ leg.id ]))

    # The sign's side now holds a pending transfer next to the confirmed one.
    pending_leg = create_labelled_transaction(account: @ira, label: nil, amount: 100, kind: "funds_movement")
    Transfer.insert_all([ { inflow_transaction_id: leg.entryable_id, outflow_transaction_id: pending_leg.entryable_id, status: "pending", created_at: now - 1.day, updated_at: now } ])
    # Written again after the pending one, so an unordered lookup meets the pending one first.
    first_attrs = first.attributes.slice("inflow_transaction_id", "outflow_transaction_id", "status", "amount", "created_at", "updated_at")
    Transfer.where(id: first.id).delete_all
    Transfer.insert_all([ first_attrs ])

    assert_equal :external_inflow, @family_scope.classify(leg.reload)
    assert_equal({ leg.id => :external_inflow }, @family_scope.classify_ids([ leg.id ]))
  end

  test "an investment contribution from outside the scope is an external inflow" do
    transfer = create_linked_transfer(family: @family, from: @checking, to: @brokerage, amount: 1000)
    inflow = transfer.inflow_transaction.entry
    outflow = transfer.outflow_transaction.entry

    assert_equal "investment_contribution", transfer.outflow_transaction.kind
    assert_equal :external_inflow, @family_scope.classify(inflow)
    assert_equal :external_inflow, @brokerage_scope.classify(inflow)

    # Seen from a scope that contains both accounts, the same pair is internal.
    household = Portfolio::FlowClassifier.new(scope_account_ids: [ @checking.id, @brokerage.id ])
    assert_equal :internal, household.classify(inflow)
    assert_equal :internal, household.classify(outflow)
  end

  test "a transfer-kind transaction with no linked counterpart is external by sign" do
    unlinked_in = create_labelled_transaction(account: @brokerage, label: nil, amount: -800, kind: "funds_movement")
    unlinked_out = create_labelled_transaction(account: @brokerage, label: nil, amount: 200, kind: "investment_contribution")

    assert_equal :external_inflow, @family_scope.classify(unlinked_in)
    assert_equal :external_outflow, @family_scope.classify(unlinked_out)
  end

  test "a security transfer is internal only when its opposite leg is in scope" do
    security = create_portfolio_security
    out_leg, in_leg = create_security_transfer(security: security, from: @brokerage, to: @ira, qty: 10, price: 50)

    assert_equal :internal, @family_scope.classify(out_leg)
    assert_equal :internal, @family_scope.classify(in_leg)

    assert_equal :external_outflow, @brokerage_scope.classify(out_leg)
    assert_equal :external_inflow, Portfolio::FlowClassifier.new(scope_account_ids: [ @ira.id ]).classify(in_leg)

    # A Transfer trade with no opposite leg anywhere (position moved in from
    # a broker that is not tracked) is external even at family scope.
    orphan = create_portfolio_trade(account: @brokerage, security: create_portfolio_security, qty: 3, price: 20, label: "Transfer")
      .tap { |entry| entry.update!(amount: 0) }
    assert_equal :external_inflow, @family_scope.classify(orphan)
  end

  # A sweep that moved a position without cash is a security transfer under
  # another label, whichever of the labels its other leg carries.
  test "a zero-amount sweep is external unless its opposite leg is in scope" do
    [ "Transfer", "Sweep Out" ].each do |out_label|
      security = create_portfolio_security
      out_leg = journal_leg(@brokerage, security, qty: -10, label: out_label)
      in_leg = journal_leg(@ira, security, qty: 10, label: "Sweep In")

      [ @family_scope, @strict_family_scope ].each { |scope| assert_classes scope, out_leg => :internal, in_leg => :internal }
      [ @brokerage_scope, @strict_brokerage_scope ].each { |scope| assert_classes scope, out_leg => :external_outflow }
    end

    alone = journal_leg(@brokerage, create_portfolio_security, qty: 3, label: "Sweep In")
    [ @family_scope, @strict_family_scope ].each { |scope| assert_classes scope, alone => :external_inflow }
  end

  # Kraken books a conversion inside the account as a sweep of each coin. The
  # source and the label tell it apart together: Kraken's deposits carry the
  # source, other accounts' sweeps the label.
  test "a Kraken sweep stays internal, alone or paired, and is no other trade's counterpart" do
    security = create_portfolio_security
    conversion = journal_leg(@brokerage, security, qty: -10, label: "Sweep Out", source: "kraken")
    arrival = journal_leg(@ira, security, qty: 10, label: "Transfer")
    lone = journal_leg(@brokerage, create_portfolio_security, qty: 4, label: "Sweep In", source: "kraken")
    deposit = journal_leg(@brokerage, create_portfolio_security, qty: 4, label: "Transfer", source: "kraken")

    [ @family_scope, @strict_family_scope ].each do |scope|
      assert_classes scope, conversion => :internal, arrival => :external_inflow, lone => :internal, deposit => :external_inflow
    end
  end

  # With cash it is a purchase or a sale, as any trade with an amount is.
  test "a sweep with a cash amount stays internal and is no counterpart" do
    security = create_portfolio_security
    bought = create_portfolio_trade(account: @ira, security: security, qty: 10, price: 50, label: "Sweep In")
    journal_out = journal_leg(@brokerage, security, qty: -10, label: "Transfer")

    [ @family_scope, @strict_family_scope ].each do |scope|
      assert_classes scope, bought => :internal, journal_out => :external_outflow
    end
  end

  test "a sweep of no units stays internal and pairs with nothing" do
    security = create_portfolio_security
    empty_sweep = journal_leg(@brokerage, security, qty: 0, label: "Sweep In")
    empty_transfer = journal_leg(@ira, security, qty: 0, label: "Transfer")

    [ @family_scope, @strict_family_scope ].each do |scope|
      assert_classes scope, empty_sweep => :internal, empty_transfer => :external_outflow
    end
  end

  # The Ruby and SQL lookups of the opposite leg agree on which legs are live.
  test "an excluded security transfer leg does not count as the opposite leg" do
    security = create_portfolio_security
    out_leg, in_leg = create_security_transfer(security: security, from: @brokerage, to: @ira, qty: 10, price: 50)

    assert_equal :internal, @family_scope.classify(out_leg)
    assert_equal :internal, @family_scope.classify_ids([ out_leg.id ])[out_leg.id]

    in_leg.update_columns(excluded: true)

    assert_equal :external_outflow, @family_scope.classify(out_leg)
    assert_equal :external_outflow, @family_scope.classify_ids([ out_leg.id ])[out_leg.id]
  end

  # include_excluded asks for an excluded leg to be read as live, so the
  # opposite leg's lookup has to read it as live too. Otherwise the excluded
  # leg finds its live counterpart and is internal, while the live leg cannot
  # see the excluded one and is external: one move, two answers.
  test "include_excluded counts an excluded leg as the opposite leg of a security transfer" do
    security = create_portfolio_security
    out_leg, in_leg = create_security_transfer(security: security, from: @brokerage, to: @ira, qty: 10, price: 50)
    out_leg.update_columns(excluded: true)
    including = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], include_excluded: true)

    assert_equal :internal, including.classify(out_leg)
    assert_equal :internal, including.classify(in_leg)
    assert_equal({ out_leg.id => :internal, in_leg.id => :internal }, including.classify_ids([ out_leg.id, in_leg.id ]))

    # Without the option the excluded leg is not a flow and does not count as
    # the live leg's counterpart, as before.
    assert_nil @family_scope.classify(out_leg)
    assert_equal :external_inflow, @family_scope.classify(in_leg)
    assert_equal({ out_leg.id => nil, in_leg.id => :external_inflow }, @family_scope.classify_ids([ out_leg.id, in_leg.id ]))
  end

  # The opposite leg has to sit in another account. One in the same account
  # is a second move of the same position, not where this one came from. Once
  # a leg in another account joins, the in-leg has a counterpart in another
  # account, that leg has the in-leg, and the same-account leg still has none.
  #
  # The SQL form compares the entry's account with the lowest and the
  # highest account id among the opposite legs, so the scenario runs with
  # fixed ids in both orders: the other account's id below the in-leg's, and
  # above it.
  test "a security transfer's opposite leg in its own account is not its counterpart" do
    low = @family.accounts.create!(id: "00000000-0000-4000-8000-000000000001", name: "Low", balance: 1000, cash_balance: 0, currency: "USD", accountable: Investment.new)
    high = @family.accounts.create!(id: "ffffffff-ffff-4fff-bfff-fffffffffffe", name: "High", balance: 1000, cash_balance: 0, currency: "USD", accountable: Investment.new)
    scope = Portfolio::FlowClassifier.new(scope_account_ids: [ low.id, high.id ])

    [ [ low, high ], [ high, low ] ].each do |own, other|
      security = create_portfolio_security

      in_leg = create_portfolio_trade(account: own, security: security, qty: 10, price: 50, label: "Transfer")
      same_account_out = create_portfolio_trade(account: own, security: security, qty: -10, price: 50, label: "Transfer")

      assert_equal :external_inflow, scope.classify(in_leg)
      assert_equal :external_inflow, scope.classify_ids([ in_leg.id ])[in_leg.id]

      other_out = create_portfolio_trade(account: other, security: security, qty: -10, price: 50, label: "Transfer")
      ids = [ in_leg.id, same_account_out.id, other_out.id ]

      expected = { in_leg.id => :internal, same_account_out.id => :external_outflow, other_out.id => :internal }
      assert_equal expected, ids.index_with { |id| scope.classify(Entry.find(id)) }, "own account #{own.name}"
      assert_equal expected, scope.classify_ids(ids), "own account #{own.name}"
    end
  end

  test "an unlabelled or Other trade is internal" do
    unlabelled = create_portfolio_trade(account: @brokerage, qty: 2, price: 10, label: nil)
    unlabelled.entryable.update!(investment_activity_label: nil)
    other = create_portfolio_trade(account: @brokerage, qty: -2, price: 10, label: "Other")

    assert_nil unlabelled.entryable.reload.investment_activity_label
    assert_equal :internal, @family_scope.classify(unlabelled)
    assert_equal :internal, @family_scope.classify(other)
  end

  test "an unlabelled standard transaction is external by sign" do
    deposit = create_labelled_transaction(account: @brokerage, label: nil, amount: -150)
    withdrawal = create_labelled_transaction(account: @brokerage, label: "Other", amount: 75)

    assert_equal :external_inflow, @family_scope.classify(deposit)
    assert_equal :external_outflow, @family_scope.classify(withdrawal)
  end

  test "a pending flag that is not a boolean is read the same way by both forms" do
    # ActiveModel::Type::Boolean is the Ruby definition, so anything present
    # that is not one of its false values is pending. The SQL form used to
    # cast with ::boolean, which disagrees ('no' is false to PostgreSQL and
    # true to ActiveModel) and raises on anything it cannot parse.
    shapes = { "no" => nil, "maybe" => nil, "true" => nil, "false" => :income, "0" => :income, "" => :income }

    shapes.each do |flag, expected|
      entry = create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -10, extra: { "plaid" => { "pending" => flag } })

      if expected.nil?
        assert_nil @family_scope.classify(entry.reload), "Ruby, pending=#{flag.inspect}"
        assert_nil @family_scope.classify_ids([ entry.id ])[entry.id], "SQL, pending=#{flag.inspect}"
      else
        assert_equal expected, @family_scope.classify(entry.reload), "Ruby, pending=#{flag.inspect}"
        assert_equal expected, @family_scope.classify_ids([ entry.id ])[entry.id], "SQL, pending=#{flag.inspect}"
      end
    end
  end

  test "excluded entries, pending transactions and valuations are not classified" do
    excluded = create_portfolio_trade(account: @brokerage, qty: 1, price: 10, excluded: true)
    pending = create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -10, extra: { "simplefin" => { "pending" => true } })
    valuation = @brokerage.entries.create!(name: "Valuation", date: Date.current, amount: 1000, currency: "USD", entryable: Valuation.new(kind: "reconciliation"))

    assert_nil @family_scope.classify(excluded)
    assert_nil @family_scope.classify(pending)
    assert_nil @family_scope.classify(valuation)
  end

  # The balance calculators still apply an excluded entry, so a reader that
  # reconciles against balances asks for it to be classified as live. Both
  # forms must honour the option the same way.
  test "include_excluded classifies an excluded entry as if it were live" do
    excluded = create_labelled_transaction(account: @brokerage, label: nil, amount: -500, excluded: true)
    including = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], include_excluded: true)

    assert_nil @family_scope.classify(excluded)
    assert_nil @family_scope.classify_ids([ excluded.id ])[excluded.id]
    assert_equal :external_inflow, including.classify(excluded)
    assert_equal :external_inflow, including.classify_ids([ excluded.id ])[excluded.id]
  end

  # An in-kind contribution or withdrawal moves units and no cash (amount 0).
  test "direction follows the trade quantity sign or the transaction amount sign" do
    inflow_trade = create_portfolio_trade(account: @brokerage, qty: 5, price: 10, label: "Contribution").tap { |e| e.update!(amount: 0) }
    outflow_trade = create_portfolio_trade(account: @brokerage, qty: -5, price: 10, label: "Withdrawal").tap { |e| e.update!(amount: 0) }
    inflow_transaction = create_labelled_transaction(account: @brokerage, label: "Withdrawal", amount: -20)

    assert_equal :external_inflow, @family_scope.classify(inflow_trade)
    assert_equal :external_outflow, @family_scope.classify(outflow_trade)
    # The label says withdrawal but money came in: the sign wins, so a
    # mislabelled row cannot flip the direction of a return.
    assert_equal :external_inflow, @family_scope.classify(inflow_transaction)
  end

  # The trades form and API keep a Contribution or Withdrawal label on a trade
  # whose amount is qty x price. The balance calculators apply it as a buy or
  # a sale: cash out, units in at the same value. Nothing crossed the scope,
  # so it is internal. Read by direction, it was an inflow summed from
  # -amount as an outflow, and a flat day read as a large return.
  test "a Contribution or Withdrawal trade that settles in cash is internal in both forms" do
    bought = create_portfolio_trade(account: @brokerage, qty: 5, price: 100, label: "Contribution")
    sold = create_portfolio_trade(account: @brokerage, qty: -5, price: 100, label: "Withdrawal")
    cash_only = create_portfolio_trade(account: @brokerage, qty: 0, price: 0, label: "Contribution").tap { |e| e.update!(amount: -500) }

    [ @family_scope, @brokerage_scope ].each do |scope|
      assert_equal :internal, scope.classify(bought)
      assert_equal :internal, scope.classify(sold)
      assert_equal :external_inflow, scope.classify(cash_only), "a qty 0 cash contribution stays external"
      assert_equal({ bought.id => :internal, sold.id => :internal, cash_only.id => :external_inflow },
                   scope.classify_ids([ bought.id, sold.id, cash_only.id ]))
    end
  end

  # Balance::SyncCache leaves a pending entry out of the balance, so a
  # counterpart that is still pending has moved nothing yet: the posted leg is
  # a flow by its own direction that day, in both forms, until the other
  # posts.
  test "a linked transfer whose counterpart is still pending is a flow by direction in both forms" do
    transfer = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 400)
    out_leg = transfer.outflow_transaction.entry
    in_leg = transfer.inflow_transaction.entry
    pending = { "plaid" => { "pending" => true } }

    transfer.inflow_transaction.update!(extra: pending)
    assert_equal :external_outflow, @family_scope.classify(out_leg.reload)
    assert_equal :external_outflow, @family_scope.classify_ids([ out_leg.id ])[out_leg.id]

    transfer.inflow_transaction.update!(extra: {})
    transfer.outflow_transaction.update!(extra: pending)
    assert_equal :external_inflow, @family_scope.classify(in_leg.reload)
    assert_equal :external_inflow, @family_scope.classify_ids([ in_leg.id ])[in_leg.id]

    transfer.outflow_transaction.update!(extra: {})
    assert_equal :internal, @family_scope.classify(in_leg.reload), "once both legs post the move is internal"
    assert_equal :internal, @family_scope.classify_ids([ in_leg.id ])[in_leg.id]
  end

  test "a split child without a label of its own takes its parent's in both forms" do
    dividend = create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -100)
    labelled, unlabelled = dividend.split!([ { name: "Part one", amount: -60 }, { name: "Part two", amount: -40 } ])
    labelled.entryable.update!(investment_activity_label: "Fee")
    unlabelled.entryable.update!(investment_activity_label: nil)

    assert_equal :income, @brokerage_scope.classify(unlabelled.reload)
    assert_equal :fee, @brokerage_scope.classify(labelled.reload), "a child's own label still wins"
    assert_equal({ labelled.id => :fee, unlabelled.id => :income }, @brokerage_scope.classify_ids([ labelled.id, unlabelled.id ]))
  end

  # A cash-only trade (qty 0) has no quantity sign to read, so its direction
  # comes from the amount, as a transaction's does. A qty-0 Fee or Interest
  # trade can be relabelled Withdrawal, Contribution or Transfer from the
  # activity-label badge.
  test "a zero-quantity external trade takes its direction from the amount" do
    withdrawal = cash_only_trade(label: "Withdrawal", amount: 500)
    contribution = cash_only_trade(label: "Contribution", amount: -500)
    in_kind = create_portfolio_trade(account: @brokerage, qty: -10, price: 0, label: "Withdrawal")

    sql = @family_scope.classify_ids([ withdrawal.id, contribution.id, in_kind.id ])

    assert_equal :external_outflow, @family_scope.classify(withdrawal)
    assert_equal :external_outflow, sql[withdrawal.id]
    assert_equal :external_inflow, @family_scope.classify(contribution)
    assert_equal :external_inflow, sql[contribution.id]
    assert_equal :external_outflow, @family_scope.classify(in_kind)
    assert_equal :external_outflow, sql[in_kind.id]
  end

  # The legs are in two accounts in scope, so only the security tells them
  # apart from a pair: dropping the security from the match makes them
  # internal.
  test "a zero-quantity Transfer trade with no opposite leg in scope takes its direction from the amount" do
    out_leg = cash_only_trade(label: "Transfer", amount: 500)
    in_leg = cash_only_trade(label: "Transfer", amount: -500, security: create_portfolio_security, account: @ira)

    sql = @family_scope.classify_ids([ out_leg.id, in_leg.id ])

    assert_equal :external_outflow, @family_scope.classify(out_leg)
    assert_equal :external_outflow, sql[out_leg.id]
    assert_equal :external_inflow, @family_scope.classify(in_leg)
    assert_equal :external_inflow, sql[in_leg.id]
  end

  # Zero is not negative, so a zero-quantity external trade with a zero amount reads as an outflow on both paths.
  test "a zero-quantity external trade with a zero amount is an outflow" do
    zero = cash_only_trade(label: "Withdrawal", amount: 0)

    assert_equal :external_outflow, @family_scope.classify(zero)
    assert_equal :external_outflow, @family_scope.classify_ids([ zero.id ])[zero.id]
  end

  # The opposite-leg match pairs on qty = -qty, which two qty-0 legs of the
  # same security and day satisfy; they stay one internal movement.
  test "two zero-quantity Transfer trades of one security on one day in scope are internal" do
    security = create_portfolio_security
    out_leg = cash_only_trade(label: "Transfer", amount: 500, security: security)
    in_leg = cash_only_trade(label: "Transfer", amount: -500, security: security, account: @ira)

    sql = @family_scope.classify_ids([ out_leg.id, in_leg.id ])

    [ out_leg, in_leg ].each do |entry|
      assert_equal :internal, @family_scope.classify(entry)
      assert_equal :internal, sql[entry.id]
    end
  end

  test "every activity label has a rule" do
    assert_equal Transaction::ACTIVITY_LABELS.sort, Portfolio::FlowClassifier::LABEL_RULES.keys.sort
    assert_equal Trade::ACTIVITY_LABELS.sort, Portfolio::FlowClassifier::LABEL_RULES.keys.sort
    assert_includes Portfolio::FlowClassifier.labels_for(:income), "Dividend"
    assert_equal %w[Fee], Portfolio::FlowClassifier.labels_for(:fee)
  end

  # An account past its cut-off has left the scope, so a transfer to it after
  # that date is external, in both forms; on the cut-off date it is still in.
  test "a transfer to an account past its cut off is external in both forms" do
    cut_off = Date.new(2026, 3, 2)
    windowed = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], active_until_dates: { @ira.id => cut_off })
    after = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 400, date: cut_off + 1.day)
    on = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 300, date: cut_off)
    security = create_portfolio_security
    security_out, = create_security_transfer(security: security, from: @brokerage, to: @ira, qty: 2, price: 50, date: cut_off + 1.day)

    after_out = after.outflow_transaction.entry
    on_out = on.outflow_transaction.entry

    assert_equal :external_outflow, windowed.classify(after_out)
    assert_equal :internal, windowed.classify(on_out)
    assert_equal :external_outflow, windowed.classify(security_out)
    assert_equal :internal, @family_scope.classify(after_out), "without a cut-off the same transfer is internal"

    sql = windowed.classify_ids([ after_out.id, on_out.id, security_out.id ])
    assert_equal :external_outflow, sql.fetch(after_out.id)
    assert_equal :internal, sql.fetch(on_out.id)
    assert_equal :external_outflow, sql.fetch(security_out.id)
  end

  test "scope_account_ids is required" do
    assert_raises(ArgumentError) { Portfolio::FlowClassifier.new }
  end

  test "the SQL form agrees with the Ruby form on every corpus entry at both scopes" do
    corpus = build_corpus

    [ @family_scope, @brokerage_scope, Portfolio::FlowClassifier.new(scope_account_ids: [ @checking.id, @brokerage.id ]) ].each do |classifier|
      ruby = corpus.to_h { |entry| [ entry.id, classifier.classify(entry.reload) ] }
      sql = classifier.classify_ids(corpus.map(&:id))

      assert_equal corpus.size, sql.size
      ruby.each do |id, ruby_class|
        entry = corpus.find { |e| e.id == id }
        message =
          "scope #{classifier.scope_account_ids.size} accounts: #{entry.name} (#{entry.entryable_type}, #{entry.entryable.try(:investment_activity_label).inspect}, kind #{entry.entryable.try(:kind).inspect})"
        if ruby_class.nil?
          assert_nil sql.fetch(id), message
        else
          assert_equal ruby_class, sql.fetch(id), message
        end
      end
    end

    assert_equal Portfolio::FlowClassifier::CLASSES.sort, @family_scope.classify_ids(corpus.map(&:id)).values.compact.uniq.sort,
      "the corpus must exercise every class"
  end

  # The same agreement under strict leg pairing, alone and combined with the
  # other options: an excluded leg read as live, and the IRA past its cut-off
  # (yesterday) for the corpus dated today.
  test "the SQL form agrees with the Ruby form on every corpus entry under strict leg pairing" do
    corpus = build_corpus
    cut_off = { @ira.id => Date.current - 1.day }
    classifiers = [
      @strict_family_scope,
      @strict_brokerage_scope,
      Portfolio::FlowClassifier.new(scope_account_ids: [ @checking.id, @brokerage.id ], strict_leg_pairing: true),
      Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], strict_leg_pairing: true, include_excluded: true),
      Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], strict_leg_pairing: true, active_until_dates: cut_off),
      Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], strict_leg_pairing: true, include_excluded: true, active_until_dates: cut_off),
      Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], include_excluded: true, active_until_dates: cut_off)
    ]

    classifiers.each do |classifier|
      ruby = corpus.to_h { |entry| [ entry.id, classifier.classify(entry.reload) ] }
      sql = classifier.classify_ids(corpus.map(&:id))

      assert_equal corpus.size, sql.size
      options = "strict #{classifier.strict_leg_pairing}, excluded #{classifier.include_excluded}, cut-offs #{classifier.active_until_dates.size}"
      ruby.each do |id, ruby_class|
        entry = corpus.find { |e| e.id == id }
        message = "#{options}, scope #{classifier.scope_account_ids.size} accounts: #{entry.name} " \
          "(#{entry.entryable_type}, #{entry.entryable.try(:investment_activity_label).inspect}, qty #{entry.entryable.try(:qty).inspect}, amount #{entry.amount})"
        if ruby_class.nil?
          assert_nil sql.fetch(id), message
        else
          assert_equal ruby_class, sql.fetch(id), message
        end
      end
    end

    strict = classifiers.first
    assert_not_equal @family_scope.classify_ids(corpus.map(&:id)), strict.classify_ids(corpus.map(&:id)),
      "the corpus must hold shapes the two modes read differently"
  end

  test "the SQL form only binds the scope ids and never interpolates entry data" do
    sql = @family_scope.sql_case

    assert_includes sql, "ARRAY['#{@brokerage.id}','#{@ira.id}']::uuid[]"
    Portfolio::FlowClassifier::LABEL_RULES.keys.each do |label|
      next if label == "Other"
      assert_includes sql, "'#{label}'"
    end
    assert_no_match(/#\{/, sql)

    # Finished SQL, not a template. If any `:name` survived here, handing the
    # CASE to sanitize_sql_array (as an earlier version did) would read it as
    # a bind variable and raise before the query ran -- which is what a label
    # carrying a colon used to do. `::` casts are not placeholders.
    placeholders = sql.gsub("::", "").scan(/:[a-zA-Z]\w*/)
    assert_empty placeholders, "sql_case must be final SQL, not a bind template"
  end

  # A cash-funded Transfer trade is a purchase (#cash_settled?), not the other
  # leg of a move. Matching it to a journal out of another account hid a real
  # withdrawal: the shares left the scope while the purchase that happened to
  # mirror them read as their arrival.
  test "under strict leg pairing a cash-funded Transfer trade is not the opposite leg of a security journal in both forms" do
    security = create_portfolio_security
    journal_out = create_portfolio_trade(account: @brokerage, security: security, qty: -5, price: 100, label: "Transfer")
      .tap { |entry| entry.update!(amount: 0) }
    bought = create_portfolio_trade(account: @ira, security: security, qty: 5, price: 100, label: "Transfer")

    assert_equal :external_outflow, @strict_family_scope.classify(journal_out)
    assert_equal :internal, @strict_family_scope.classify(bought)
    assert_equal({ journal_out.id => :external_outflow, bought.id => :internal },
                 @strict_family_scope.classify_ids([ journal_out.id, bought.id ]))
  end


  # One leg out can be the other half of one leg in, not of two. When a day
  # holds more legs on either side than a one-to-one move explains, there is
  # no telling which pair moved, so every leg is a flow by direction: the
  # unmatched units are external capital, and the matched ones net to zero.
  test "under strict leg pairing a security journal is internal only when it pairs one to one in both forms" do
    security = create_portfolio_security
    third = create_portfolio_account(@family, name: "Third")
    scope = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id, third.id ], strict_leg_pairing: true)
    out_leg = create_portfolio_trade(account: @brokerage, security: security, qty: -5, price: 100, label: "Transfer").tap { |e| e.update!(amount: 0) }
    in_one = create_portfolio_trade(account: @ira, security: security, qty: 5, price: 100, label: "Transfer").tap { |e| e.update!(amount: 0) }
    in_two = create_portfolio_trade(account: third, security: security, qty: 5, price: 100, label: "Transfer").tap { |e| e.update!(amount: 0) }

    expected = { out_leg.id => :external_outflow, in_one.id => :external_inflow, in_two.id => :external_inflow }
    assert_equal expected, [ out_leg, in_one, in_two ].index_by(&:id).transform_values { |entry| scope.classify(entry) }
    assert_equal expected, scope.classify_ids(expected.keys)

    # Without the second arrival the pair is a move again.
    in_two.update_columns(excluded: true)
    assert_equal({ out_leg.id => :internal, in_one.id => :internal }, scope.classify_ids([ out_leg.id, in_one.id ]))
    assert_equal :internal, scope.classify(out_leg)
  end


  # A leg back into the same account still counts as an opposite leg when
  # judging whether a move is one to one: with A out 5, B in 5 and A in 5, the
  # out leg has two candidates, so no leg is internal. Pairing A's out with B's
  # in alone would leave an internal outflow beside an external inflow, since
  # B's in sees A's in on its own side.
  test "under strict leg pairing a same-account opposite leg makes a security journal ambiguous in both forms" do
    security = create_portfolio_security
    out_leg = create_portfolio_trade(account: @brokerage, security: security, qty: -5, price: 100, label: "Transfer").tap { |e| e.update!(amount: 0) }
    in_other = create_portfolio_trade(account: @ira, security: security, qty: 5, price: 100, label: "Transfer").tap { |e| e.update!(amount: 0) }
    in_same = create_portfolio_trade(account: @brokerage, security: security, qty: 5, price: 100, label: "Transfer").tap { |e| e.update!(amount: 0) }

    expected = { out_leg.id => :external_outflow, in_other.id => :external_inflow, in_same.id => :external_inflow }
    assert_equal expected, [ out_leg, in_other, in_same ].index_by(&:id).transform_values { |entry| @strict_family_scope.classify(entry) }
    assert_equal expected, @strict_family_scope.classify_ids(expected.keys)

    # The lone pair across two accounts is still a move.
    in_same.update_columns(excluded: true)
    assert_equal({ out_leg.id => :internal, in_other.id => :internal }, @strict_family_scope.classify_ids([ out_leg.id, in_other.id ]))
    assert_equal :internal, @strict_family_scope.classify(out_leg)

    # Read as live, the excluded leg makes the day ambiguous again.
    including = Portfolio::FlowClassifier.new(scope_account_ids: [ @brokerage.id, @ira.id ], include_excluded: true, strict_leg_pairing: true)
    assert_equal expected, [ out_leg, in_other, in_same ].index_by(&:id).transform_values { |entry| including.classify(entry) }
    assert_equal expected, including.classify_ids(expected.keys)

    # A lone pair inside one account is not a move between accounts.
    in_other.update_columns(excluded: true)
    in_same.update_columns(excluded: false)
    assert_equal({ out_leg.id => :external_outflow, in_same.id => :external_inflow }, @strict_family_scope.classify_ids([ out_leg.id, in_same.id ]))
    assert_equal :external_outflow, @strict_family_scope.classify(out_leg)
  end


  # A Transfer-labelled trade whose amount is signed like its quantity is a
  # buy or a sale to the balance calculators, cash for units at the same
  # value, as a Contribution or Withdrawal trade is. Only the zero-amount
  # journal shape moves a position across the scope.
  test "under strict leg pairing a Transfer trade that settles in cash is internal in both forms" do
    bought = create_portfolio_trade(account: @brokerage, qty: 5, price: 100, label: "Transfer")
    sold = create_portfolio_trade(account: @brokerage, qty: -5, price: 100, label: "Transfer")
    journal = create_portfolio_trade(account: @brokerage, qty: 3, price: 20, label: "Transfer").tap { |e| e.update!(amount: 0) }

    [ @strict_family_scope, @strict_brokerage_scope ].each do |scope|
      assert_equal :internal, scope.classify(bought)
      assert_equal :internal, scope.classify(sold)
      assert_equal :external_inflow, scope.classify(journal), "the journal shape stays external"
      assert_equal({ bought.id => :internal, sold.id => :internal, journal.id => :external_inflow },
                   scope.classify_ids([ bought.id, sold.id, journal.id ]))
    end
  end

  # Each leg of a transfer moves its own account's balance on its own date.
  # Under strict leg pairing a transfer is internal only when both legs land
  # on one day; across days each leg is a flow on its day, or a daily reader
  # sees the outflow day as a loss and the inflow day as a gain. By default
  # the same transfer is one internal move, as a period total reads it.
  test "a linked transfer whose legs post on different days is a flow on each day only under strict leg pairing" do
    transfer = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 400, date: Date.new(2026, 3, 2))
    out_leg = transfer.outflow_transaction.entry
    in_leg = transfer.inflow_transaction.entry
    in_leg.update!(date: Date.new(2026, 3, 3))

    assert_equal :external_outflow, @strict_family_scope.classify(out_leg)
    assert_equal :external_inflow, @strict_family_scope.classify(in_leg)
    assert_equal({ out_leg.id => :external_outflow, in_leg.id => :external_inflow },
                 @strict_family_scope.classify_ids([ out_leg.id, in_leg.id ]))

    assert_equal :internal, @family_scope.classify(out_leg), "by default the legs' days do not matter"
    assert_equal :internal, @family_scope.classify(in_leg)
    assert_equal({ out_leg.id => :internal, in_leg.id => :internal },
                 @family_scope.classify_ids([ out_leg.id, in_leg.id ]))

    in_leg.update!(date: out_leg.date)
    assert_equal :internal, @strict_family_scope.classify(in_leg), "on one day the same transfer is internal"
    assert_equal :internal, @strict_family_scope.classify_ids([ out_leg.id ])[out_leg.id]
  end

  private
    # A position moved without cash.
    def journal_leg(account, security, qty:, label:, source: nil)
      create_portfolio_trade(account: account, security: security, qty: qty, price: 0, label: label)
        .tap { |entry| entry.update!(amount: 0, source: source) }
    end

    # Both forms of the classifier give each entry its class.
    def assert_classes(scope, expected)
      expected = expected.transform_keys(&:id)
      entries = Entry.find(expected.keys)

      assert_equal expected, entries.to_h { |entry| [ entry.id, scope.classify(entry) ] }.slice(*expected.keys)
      assert_equal expected, scope.classify_ids(expected.keys).slice(*expected.keys)
    end

    # A cash-only trade: qty 0 and price 0, with the money on the entry's
    # amount (positive is money out).
    def cash_only_trade(label:, amount:, account: @brokerage, security: create_portfolio_security)
      create_portfolio_trade(account: account, security: security, qty: 0, price: 0, label: label).tap { |entry| entry.update!(amount: amount) }
    end

    # One entry per contract row plus the shapes each provider writes, at
    # every position the classifier branches on.
    def build_corpus
      security = create_portfolio_security
      entries = []
      entries << create_income_trade(account: @brokerage, label: "Dividend", amount: 50)
      entries << create_income_transaction(account: @brokerage, label: "Dividend", amount: 12, extra_shape: :flat)
      entries << create_income_transaction(account: @ira, label: "Dividend", amount: 12, extra_shape: :nested)
      entries << create_plaid_dividend_trade(account: @brokerage)
      entries << create_income_trade(account: @brokerage, label: "Interest", amount: 4)
      entries << create_income_transaction(account: @brokerage, label: "Interest", amount: 4, extra_shape: :none)
      entries << create_portfolio_trade(account: @brokerage, qty: 0, price: 0, label: "Fee").tap { |e| e.update!(amount: 9.95) }
      entries << create_labelled_transaction(account: @brokerage, label: "Fee", amount: 1.5)
      entries << create_portfolio_trade(account: @brokerage, qty: 10, price: 100, fee: 5)
      entries << create_portfolio_trade(account: @brokerage, qty: -4, price: 110, fee: 5, fee_in_amount: false)
      entries << create_portfolio_trade(account: @ira, qty: 1, price: 50, label: "Reinvestment")
      [ "Sweep In", "Sweep Out", "Exchange" ].each do |label|
        entries << create_portfolio_trade(account: @brokerage, qty: 5, price: 1, label: label)
        entries << create_labelled_transaction(account: @ira, label: label, amount: -5)
      end
      entries << create_labelled_transaction(account: @brokerage, label: "Contribution", amount: -1000)
      entries << create_labelled_transaction(account: @brokerage, label: "Withdrawal", amount: 250)
      entries << create_labelled_transaction(account: @ira, label: "Contribution", amount: -300, kind: "funds_movement")
      entries << create_portfolio_trade(account: @brokerage, qty: 5, price: 10, label: "Contribution")
      entries << create_portfolio_trade(account: @brokerage, qty: -5, price: 10, label: "Withdrawal")
      entries << create_portfolio_trade(account: @brokerage, qty: 5, price: 10, label: "Contribution").tap { |e| e.update!(amount: 0) }
      entries << create_portfolio_trade(account: @brokerage, qty: -5, price: 10, label: "Withdrawal").tap { |e| e.update!(amount: 0) }

      internal_transfer = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 400, source_fee_amount: 1)
      entries << internal_transfer.outflow_transaction.entry
      entries << internal_transfer.inflow_transaction.entry
      entries << internal_transfer.fee_transactions.first.entry

      contribution = create_linked_transfer(family: @family, from: @checking, to: @brokerage, amount: 1000)
      entries << contribution.outflow_transaction.entry
      entries << contribution.inflow_transaction.entry

      staggered = create_linked_transfer(family: @family, from: @brokerage, to: @ira, amount: 300)
      staggered.inflow_transaction.entry.update!(date: 1.day.from_now.to_date)
      entries << staggered.outflow_transaction.entry
      entries << staggered.inflow_transaction.entry

      entries << create_labelled_transaction(account: @brokerage, label: nil, amount: -800, kind: "funds_movement")
      entries << create_labelled_transaction(account: @ira, label: nil, amount: 200, kind: "investment_contribution")
      entries << create_labelled_transaction(account: @brokerage, label: "Transfer", amount: 60)

      entries.concat(create_security_transfer(security: security, from: @brokerage, to: @ira, qty: 10, price: 50))
      entries << create_portfolio_trade(account: @brokerage, security: create_portfolio_security, qty: 3, price: 20, label: "Transfer")
        .tap { |entry| entry.update!(amount: 0) }
      entries << create_portfolio_trade(account: @brokerage, security: security, qty: -10, price: 50, label: "Transfer", date: 1.day.ago.to_date)
        .tap { |entry| entry.update!(amount: 0) }
      entries << create_portfolio_trade(account: @brokerage, security: create_portfolio_security, qty: 4, price: 25, label: "Transfer")

      entries << create_portfolio_trade(account: @brokerage, qty: 2, price: 10).tap { |e| e.entryable.update!(investment_activity_label: nil) }
      entries << create_portfolio_trade(account: @brokerage, qty: -2, price: 10, label: "Other")
      entries << create_labelled_transaction(account: @brokerage, label: nil, amount: -150)
      entries << create_labelled_transaction(account: @brokerage, label: "Other", amount: 75)

      entries << create_portfolio_trade(account: @brokerage, qty: 1, price: 10, excluded: true)
      entries << create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -10, extra: { "plaid" => { "pending" => true } })
      # Providers write real booleans, but the flag is whatever arrived. A
      # string PostgreSQL would read as a boolean and one it cannot read at
      # all both have to classify the same way in Ruby and in SQL -- the
      # second used to abort the whole query rather than one entry.
      entries << create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -11, extra: { "plaid" => { "pending" => "no" } })
      entries << create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -12, extra: { "plaid" => { "pending" => "maybe" } })
      entries << create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -13, extra: { "plaid" => { "pending" => "false" } })
      entries.concat(create_labelled_transaction(account: @brokerage, label: "Dividend", amount: -20)
        .split!([ { name: "Split dividend one", amount: -15 }, { name: "Split dividend two", amount: -5 } ]))
      entries << @brokerage.entries.create!(name: "Valuation", date: Date.current, amount: 1000, currency: "USD", entryable: Valuation.new(kind: "reconciliation"))

      # Shapes the strict pairing reads differently: a cash-only Transfer
      # trade (qty 0), a journal out with two candidate legs back (one in its
      # own account), a cash-funded Transfer buy mirroring a journal out, and
      # a journal pair with one leg excluded.
      entries << create_portfolio_trade(account: @brokerage, security: create_portfolio_security, qty: 0, price: 0, label: "Transfer")
        .tap { |entry| entry.update!(amount: -100) }
      ambiguous = create_portfolio_security
      entries.concat(create_security_transfer(security: ambiguous, from: @brokerage, to: @ira, qty: 5, price: 10))
      entries << create_portfolio_trade(account: @brokerage, security: ambiguous, qty: 5, price: 10, label: "Transfer")
        .tap { |entry| entry.update!(amount: 0) }
      mirrored = create_portfolio_security
      entries << create_portfolio_trade(account: @brokerage, security: mirrored, qty: -5, price: 100, label: "Transfer")
        .tap { |entry| entry.update!(amount: 0) }
      entries << create_portfolio_trade(account: @ira, security: mirrored, qty: 5, price: 100, label: "Transfer")
      flagged_out, flagged_in = create_security_transfer(security: create_portfolio_security, from: @brokerage, to: @ira, qty: 2, price: 30)
      flagged_out.update_columns(excluded: true)
      entries << flagged_out << flagged_in

      # Sweeps that moved a position without cash: a pair, one alone, and a
      # Kraken conversion with both its legs and with one.
      swept = create_portfolio_security
      entries << journal_leg(@brokerage, swept, qty: -7, label: "Sweep Out")
      entries << journal_leg(@ira, swept, qty: 7, label: "Sweep In")
      entries << journal_leg(@brokerage, create_portfolio_security, qty: 7, label: "Sweep In")
      entries << journal_leg(@brokerage, create_portfolio_security, qty: -6, label: "Sweep Out", source: "kraken")
      entries << journal_leg(@brokerage, create_portfolio_security, qty: 12, label: "Sweep In", source: "kraken")
      entries
    end
end
