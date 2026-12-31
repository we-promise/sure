require "test_helper"

class Trade::VestFormTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @account = accounts(:investment)
    @family = @account.family
    @pay = @family.categories.create!(name: "RSU income")
    @federal = @family.categories.create!(name: "Federal tax")
    @state = @family.categories.create!(name: "State tax")
  end

  # 100 vested at 10: 70 received, 30 withheld for taxes paid as two lines.
  test "a vest is the shares, the gross pay as income, and each tax line, with no cash left" do
    form = vest_form(
      vested_qty: 100, units_withheld: 30, price: 10, income_category_id: @pay.id,
      tax_lines: [ { name: "Federal income tax", category_id: @federal.id, amount: 220 }, { name: "State income tax", category_id: @state.id, amount: 80 } ]
    )

    assert_difference -> { @account.entries.count }, 4 do
      assert form.save, form.errors.full_messages.to_sentence
    end

    vest = form.entry
    assert_equal Trade::VEST_LABEL, vest.trade.investment_activity_label
    assert_equal 70, vest.trade.qty
    assert_equal 30, vest.trade.units_withheld
    assert_equal 700, vest.amount, "the shares are paid for from the pay, as a buy is"

    income = vest.vest_parts.find { |part| part.amount.negative? }
    assert_equal(-1000, income.amount)
    assert_equal @pay, income.transaction.category
    assert_equal Trade::VestForm::INCOME_LABEL, income.transaction.investment_activity_label
    assert_equal "AAPL vest income", income.name

    taxes = vest.vest_parts.select { |part| part.amount.positive? }.sort_by(&:amount)
    assert_equal [ 80, 220 ], taxes.map(&:amount)
    assert_equal [ @state, @federal ], taxes.map { |tax| tax.transaction.category }
    assert_equal [ Trade::VestForm::TAX_LABEL ], taxes.map { |tax| tax.transaction.investment_activity_label }.uniq
    assert_equal "Federal income tax", taxes.last.name

    assert_equal 0, form.cash_left
    assert_equal 0, @account.entries.where(id: [ vest.id, *vest.vest_parts.map(&:id) ]).sum(:amount)
  end

  test "with no tax lines, the withheld shares' value is one tax line" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)

    assert form.save, form.errors.full_messages.to_sentence

    taxes = form.entry.vest_parts.select { |part| part.amount.positive? }
    assert_equal [ 300 ], taxes.map(&:amount)
    assert_equal "Taxes withheld", taxes.first.name
  end

  test "a tax with no name is named after its category" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10,
                     tax_lines: [ { category_id: @federal.id, amount: "200" }, { amount: "100" } ])
    assert form.save, form.errors.full_messages.to_sentence

    assert_equal [ "Taxes withheld", @federal.name ], Trade::VestForm.parts_of(form.entry).second.sort_by(&:amount).map(&:name)
  end

  test "a tax with no name takes the category's name as the form shows it" do
    Category.any_instance.stubs(:display_name).returns("Shown name")
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { category_id: @federal.id, amount: "300" } ])
    assert form.save, form.errors.full_messages.to_sentence

    assert_equal [ "Shown name" ], Trade::VestForm.parts_of(form.entry).second.map(&:name)
  end

  test "with nothing withheld and no tax lines, there is only the income" do
    form = vest_form(vested_qty: 10, price: 25)

    assert form.save, form.errors.full_messages.to_sentence
    assert_equal [ -250 ], form.entry.vest_parts.map(&:amount)
  end

  test "the default tax nets the vest's entries to zero as they're stored" do
    form = vest_form(vested_qty: 2, units_withheld: 1, price: BigDecimal("10.00006"))
    assert form.save, form.errors.full_messages.to_sentence

    assert_equal 0, form.entry.amount + form.entry.vest_parts.sum(:amount)
  end

  test "cash left is what the stored entries leave, with each entered tax rounded as saved" do
    form = vest_form(vested_qty: 2, units_withheld: 1, price: 10, tax_lines: [ { name: "Federal", amount: "10.00006" } ])
    assert form.save, form.errors.full_messages.to_sentence

    assert_equal BigDecimal("-0.0001"), form.cash_left
    assert_equal(-form.cash_left, form.entry.amount + form.entry.vest_parts.sum(:amount))
  end

  test "taxes that differ from the withheld shares leave the difference as cash" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 280 } ])

    assert form.save
    assert_equal 20, form.cash_left
  end

  test "a category from another family is no category" do
    other = families(:empty).categories.create!(name: "Not theirs")
    form = vest_form(vested_qty: 10, price: 25, income_category_id: other.id)

    assert form.save
    assert_nil form.entry.vest_parts.first.transaction.category
  end

  test "reopening a vest fills the form from its entries, and saving replaces them" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, income_category_id: @pay.id,
                     tax_lines: [ { name: "Federal", category_id: @federal.id, amount: 300 } ])
    form.save
    vest = form.entry

    reopened = Trade::VestForm.for(vest.reload)
    assert_equal 100, reopened.vested_qty
    assert_equal 30, reopened.units_withheld
    assert_equal @pay.id, reopened.income_category_id
    assert_equal [ [ "Federal", @federal.id, 300 ] ], reopened.tax_lines.map { |line| [ line.name, line.category_id, line.amount ] }

    part_ids = vest.vest_parts.pluck(:id).sort
    reopened.assign_attributes(vested_qty: 100, units_withheld: 40,
                               tax_lines: [ { id: reopened.tax_lines.first.id, name: "Federal", category_id: @federal.id, amount: 400 } ])
    assert reopened.save, reopened.errors.full_messages.to_sentence

    vest.reload
    assert_equal 60, vest.trade.qty
    assert_equal 600, vest.amount
    assert_equal [ -1000, 400 ], vest.vest_parts.map(&:amount).sort
    assert_equal part_ids, vest.vest_parts.pluck(:id).sort, "the same entries, updated in place"
  end

  test "a reopened vest works out its generated tax again, and keeps a typed one" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    tax = Trade::VestForm.parts_of(form.entry).second.first

    reopened = Trade::VestForm.for(form.entry.reload)
    assert reopened.tax_lines.none?(&:amount), "the generated tax isn't shown as typed in"
    reopened.assign_attributes(units_withheld: 20)
    assert reopened.save, reopened.errors.full_messages.to_sentence
    assert_equal [ [ tax.id, 200 ] ], Trade::VestForm.parts_of(form.entry.reload).second.map { |part| [ part.id, part.amount ] }

    typed = Trade::VestForm.for(form.entry.reload)
    typed.assign_attributes(tax_lines: [ { name: "Federal", amount: 150 } ])
    typed.save
    again = Trade::VestForm.for(form.entry.reload)
    again.assign_attributes(units_withheld: 10)
    assert again.save, again.errors.full_messages.to_sentence
    assert_equal [ 150 ], Trade::VestForm.parts_of(form.entry.reload).second.map(&:amount)
  end

  test "a generated tax keeps its entry, name, and category when it's worked out again or typed over" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    tax = Trade::VestForm.parts_of(form.entry).second.first
    tax.update!(name: "RSU withholding", notes: "from the paystub")
    tax.transaction.update!(category: @federal)

    assert Trade::VestForm.for(form.entry.reload).save
    tax.reload
    assert_equal [ "RSU withholding", @federal.id, 300 ], [ tax.name, tax.transaction.category_id, tax.amount ]

    typed = Trade::VestForm.for(form.entry.reload)
    typed.assign_attributes(tax_lines: [ { name: "Federal", category_id: @federal.id, amount: 250 } ])
    assert typed.save, typed.errors.full_messages.to_sentence
    assert_equal [ [ tax.id, 250, "from the paystub" ] ], Trade::VestForm.parts_of(form.entry.reload).second.map { |part| [ part.id, part.amount, part.notes ] }
  end

  test "a vest worth nothing at the precision it's stored is refused" do
    form = vest_form(vested_qty: BigDecimal("0.0000000000000000014"), units_withheld: BigDecimal("0.000000000000000001"), price: 10)

    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.vested_too_small")
  end

  test "a reopened vest saves the same amounts, with quantities and price read back as stored" do
    form = vest_form(vested_qty: BigDecimal("1.9999999999999999999"), units_withheld: 1, price: BigDecimal("10.00015"))
    assert form.save, form.errors.full_messages.to_sentence
    amounts = -> { [ form.entry.reload.amount, *Trade::VestForm.parts_of(form.entry).flatten.compact.map(&:amount) ] }
    first = amounts.()

    assert Trade::VestForm.for(form.entry).save
    assert_equal first, amounts.()
  end

  test "a number too large to record is refused, not left to the database" do
    [ { vested_qty: 1, price: 1_000_000_000 }, { vested_qty: 10**16, price: 1 },
      { vested_qty: 100, price: 10, tax_lines: [ { name: "Federal", category_id: @federal.id, amount: 10**15 } ] } ].each do |attrs|
      form = vest_form(**attrs)
      assert_not form.save, attrs.inspect
      assert_includes form.errors[:base], I18n.t("vests.form.too_large"), attrs.inspect
    end

    form = vest_form(vested_qty: 1, price: 999_999_999)
    assert form.save, form.errors.full_messages.to_sentence
  end

  test "a price that rounds to zero as stored is refused" do
    form = vest_form(vested_qty: 10, price: BigDecimal("0.00000000001"))

    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.price_too_small")
  end

  test "a save that waited for another takes over the tax that save generated" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 300 } ])
    form.save
    first, second = 2.times.map { Trade::VestForm.for(Entry.find(form.entry.id)).tap { |f| f.tax_lines = [] } }

    assert first.save
    generated = Trade::VestForm.parts_of(form.entry.reload).second.sole
    assert second.save, second.errors.full_messages.to_sentence
    assert_equal [ generated.id ], Trade::VestForm.parts_of(form.entry.reload).second.map(&:id)
  end

  test "saving the vest again keeps what the user added to its income and taxes" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 200 }, { name: "State", amount: 100 } ])
    form.save
    federal = form.entry.vest_parts.find { |part| part.name == "Federal" }
    federal.update!(notes: "paystub 2026-11-15")

    reopened = Trade::VestForm.for(form.entry.reload)
    reopened.assign_attributes(price: 11, tax_lines: [ { id: federal.id, name: "Federal", amount: 230 } ])
    assert reopened.save, reopened.errors.full_messages.to_sentence

    federal.reload
    assert_equal "paystub 2026-11-15", federal.notes
    assert_equal 230, federal.amount
    assert_equal [ federal.id ], Trade::VestForm.parts_of(form.entry.reload).second.map(&:id), "the State line is gone"
  end

  test "clearing one tax line keeps the entry of each line left, whatever its position" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 200 }, { name: "State", amount: 100 } ])
    form.save
    federal, state = Trade::VestForm.parts_of(form.entry).second
    state.update!(notes: "state paystub line")

    reopened = Trade::VestForm.for(form.entry.reload)
    reopened.assign_attributes(tax_lines: [ { id: federal.id, name: "", amount: "" }, { id: state.id, name: "State", amount: 100 } ])
    assert reopened.save, reopened.errors.full_messages.to_sentence

    assert_equal [ state.id ], Trade::VestForm.parts_of(form.entry.reload).second.map(&:id)
    assert_equal "state paystub line", state.reload.notes
    assert_not Entry.exists?(federal.id)
  end

  test "a tax line's id from another vest is a new line, not that vest's entry" do
    other = vest_form(vested_qty: 10, units_withheld: 3, price: 10)
    other.save
    others_tax = Trade::VestForm.parts_of(other.entry).second.first

    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { id: others_tax.id, name: "Federal", amount: 300 } ])
    assert form.save

    assert_equal 30, others_tax.reload.amount
    saved = Trade::VestForm.parts_of(form.entry).second
    assert_equal [ [ "Federal", 300 ] ], saved.map { |tax| [ tax.name, tax.amount ] }
    assert_not_equal others_tax.id, saved.first.id
  end

  # 100 vested at 10; 30 sold for taxes at the vest price with a 5 fee.
  test "shares sold for taxes are a sale from the vest's lot, and their proceeds the default tax" do
    @account.update!(cost_basis_method: "fifo")
    form = vest_form(vested_qty: 100, price: 10, sold_qty: 30, sold_fee: 5)

    assert_difference -> { @account.entries.count }, 4 do
      assert form.save, form.errors.full_messages.to_sentence
    end

    income, taxes, sale = Trade::VestForm.parts_of(form.entry)
    assert_equal(-1000, income.amount)
    assert_equal(-30, sale.trade.qty)
    assert_equal 10, sale.trade.price
    assert_equal 5, sale.trade.fee
    assert_equal(-295, sale.amount)
    assert_equal form.entry.id, sale.trade.lot_source_entry_id
    assert_equal [ 295 ], taxes.map(&:amount)
    assert_equal 0, form.cash_left
  end

  test "a sale for taxes in an average-cost account names no lot, and keeps its own price" do
    form = vest_form(vested_qty: 100, price: 10, sold_qty: 30, sold_price: 10.5)
    form.save

    sale = Trade::VestForm.parts_of(form.entry).last
    assert_equal BigDecimal("10.5"), sale.trade.price
    assert_nil sale.trade.lot_source_entry_id
  end

  test "reopening a vest fills in its sale, and clearing the shares sold removes it" do
    form = vest_form(vested_qty: 100, price: 10, sold_qty: 30, sold_fee: 5)
    form.save

    reopened = Trade::VestForm.for(form.entry.reload)
    assert_equal [ 30, 10, 5 ], [ reopened.sold_qty, reopened.sold_price, reopened.sold_fee ]

    reopened.assign_attributes(sold_qty: "", tax_lines: [])
    assert_difference -> { @account.entries.count }, -2, "the sale and its default tax line" do
      assert reopened.save, reopened.errors.full_messages.to_sentence
    end
  end

  test "a vest's sale for taxes changes and is deleted only with the vest" do
    @account.update!(cost_basis_method: "fifo")
    form = vest_form(vested_qty: 100, price: 10, sold_qty: 30)
    form.save
    sale = Trade::VestForm.parts_of(form.entry).third

    assert_not sale.update(amount: 1)
    assert_not sale.trade.update(qty: -1)
    assert_not sale.trade.reload.update(lot_source_entry_id: nil)
    error = assert_raises(Entry::VestPartDeletionError) { sale.reload.destroy_unless_split_part_transferred! }
    assert_equal I18n.t("activerecord.errors.models.entry.vest_part_deletion.sale"), error.message
    assert Entry.exists?(sale.id)
  end

  test "with a sale, the default tax still nets the vest's entries to zero as they're stored" do
    form = vest_form(vested_qty: 7, price: BigDecimal("10.00006"), sold_qty: 3, sold_fee: BigDecimal("0.00003"))
    assert form.save, form.errors.full_messages.to_sentence

    assert_equal 0, form.entry.amount + form.entry.vest_parts.sum(:amount)
  end

  test "a sale's fee is checked against what the shares sold for, both as stored" do
    form = vest_form(vested_qty: 100, price: BigDecimal("10.00006"), sold_qty: 1, sold_fee: BigDecimal("10.00007"))
    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.sold_fee_exceeds_proceeds")

    form = vest_form(vested_qty: 100, price: 10, sold_qty: 1, sold_fee: BigDecimal("10.00004"))
    assert form.save, "a fee stored as 10.0000 is the whole of 10 in proceeds: #{form.errors.full_messages.to_sentence}"
  end

  test "a sale's proceeds come from its values as stored, so saving again changes nothing" do
    form = vest_form(vested_qty: 100, price: BigDecimal("10.00006"), sold_qty: 1, sold_fee: BigDecimal("0.00004"))
    assert form.save, form.errors.full_messages.to_sentence
    amounts = -> { [ form.entry.reload.amount, *Trade::VestForm.parts_of(form.entry).flatten.compact.map(&:amount) ] }
    before = amounts.call

    assert Trade::VestForm.for(form.entry.reload).save
    assert_equal before, amounts.call
  end

  test "a sale number too large to record is refused" do
    [ { sold_qty: 1, sold_price: 1_000_000_000 }, { sold_qty: 1, sold_fee: 10**15 } ].each do |attrs|
      form = vest_form(vested_qty: 100, price: 10, **attrs)
      assert_not form.save, attrs.inspect
      assert_includes form.errors[:base], I18n.t("vests.form.too_large"), attrs.inspect
    end
  end

  test "clearing the shares sold removes the sale, whatever is left in its price and fee" do
    form = vest_form(vested_qty: 100, price: 10)
    assert form.save, form.errors.full_messages.to_sentence

    [ { sold_qty: "", sold_price: "0" }, { sold_qty: "0", sold_price: "abc", sold_fee: "-1" } ].each do |attrs|
      # Each case starts from a vest that has a sale, so it shows the clearing removes one.
      with_sale = Trade::VestForm.for(form.entry.reload).tap { |again| again.assign_attributes(sold_qty: 30) }
      assert with_sale.save, with_sale.errors.full_messages.to_sentence
      assert Trade::VestForm.parts_of(form.entry.reload).third, "#{attrs.inspect}: a sale to clear"

      reopened = Trade::VestForm.for(form.entry.reload)
      reopened.assign_attributes(attrs)
      assert reopened.save, "#{attrs.inspect}: #{reopened.errors.full_messages.to_sentence}"
      assert_nil Trade::VestForm.parts_of(form.entry.reload).third, attrs.inspect
    end
  end

  test "a sale's quantity or price that rounds to zero as stored is refused, not dropped" do
    form = vest_form(vested_qty: 100, price: 10, sold_qty: 30)
    form.save

    [ { sold_qty: BigDecimal("0.0000000000000000004") }, { sold_price: BigDecimal("0.00000000001") } ].each do |attrs|
      reopened = Trade::VestForm.for(form.entry.reload)
      reopened.assign_attributes(attrs)
      assert_not reopened.save, attrs.inspect
      assert_includes reopened.errors[:base], I18n.t("vests.form.sold_too_small")
    end
    assert_equal(-30, Trade::VestForm.parts_of(form.entry.reload).third.trade.qty)
  end

  test "all the shares received can be sold, compared at the precision they're stored" do
    qty = BigDecimal("1.0000000000000000006")
    form = vest_form(vested_qty: qty, price: 10, sold_qty: qty)

    assert form.save, form.errors.full_messages.to_sentence
  end

  test "a sale's fee can't be more than what the shares sold for" do
    form = vest_form(vested_qty: 100, price: 10, sold_qty: 1, sold_fee: 20)

    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.sold_fee_exceeds_proceeds")
  end

  test "a vest cannot sell more shares for taxes than it received" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, sold_qty: 71)

    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.sold_exceeds_received")
  end

  # 1 share vests at 10 and the plan withholds it: the pay and its tax are
  # still on the W-2, but no share reaches the account.
  test "a vest can withhold every share: its pay and tax are recorded, with no shares" do
    form = vest_form(vested_qty: 1, units_withheld: 1, price: 10, manual_ticker: "VESTONLY")
    assert form.save, form.errors.full_messages.to_sentence

    vest = form.entry.reload
    income, taxes = Trade::VestForm.parts_of(vest)
    assert_equal [ 0, 1, 0 ], [ vest.trade.qty, vest.trade.units_withheld, vest.amount ]
    assert_equal [ -10, [ 10 ] ], [ income.amount, taxes.map(&:amount) ]
    assert_equal 0, form.cash_left

    reopened = Trade::VestForm.for(vest)
    assert_equal [ 1, 1 ], [ reopened.vested_qty, reopened.units_withheld ]
    assert reopened.save, reopened.errors.full_messages.to_sentence
    assert_equal [ 0, -10, 10 ], [ vest.reload.amount, *Trade::VestForm.parts_of(vest).flatten.compact.map(&:amount) ]
  end

  test "a vest withholding every share, given past the places a share count keeps, records no shares below zero" do
    shares = BigDecimal("1.0000000000000000005")
    form = vest_form(vested_qty: shares, units_withheld: shares, price: 10, manual_ticker: "VESTONLY")
    assert form.save, form.errors.full_messages.to_sentence

    vest = form.entry.reload
    assert_equal 0, vest.trade.qty
    assert Trade::VestForm.for(vest).save, "the reopened vest saves again"
  end

  test "a vest withholding more shares than vested, past the places a share count keeps, is refused" do
    form = vest_form(vested_qty: BigDecimal("1.0000000000000000004"), units_withheld: BigDecimal("1.0000000000000000005"), price: 10)

    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.withheld_exceeds_vested")
  end

  test "a vest that withholds every share adds no lot, under fifo or average cost" do
    %w[fifo average].each do |method|
      account = @family.accounts.create!(name: "Plan #{method}", balance: 0, currency: "USD",
                                         accountable: Investment.new, cost_basis_method: method)
      first = vest_form(account: account, vested_qty: 10, units_withheld: 0, price: 10, manual_ticker: "VESTONLY", date: 2.days.ago.to_date)
      assert first.save
      assert vest_form(account: account, vested_qty: 1, units_withheld: 1, price: 50, manual_ticker: "VESTONLY").save

      holding = Holding::ForwardCalculator.new(account).calculate
        .find { |h| h.security_id == first.entry.trade.security_id && h.date == Date.current }

      assert_equal [ 10, 10 ], [ holding.qty, holding.cost_basis ], method
    end
  end

  # A paystub import that already brought in the RSU pay would count it twice.
  test "excluding a vest keeps its income and every tax out of the cash flow, until it's included again" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, excluded: "1",
                     tax_lines: [ { name: "Federal", amount: 220 }, { name: "State", amount: 80 } ])
    assert form.save, form.errors.full_messages.to_sentence

    vest = form.entry.reload
    assert_equal [ true, true, true ], vest.vest_parts.map(&:excluded)
    assert_not vest.excluded?

    reopened = Trade::VestForm.for(vest)
    assert reopened.excluded
    reopened.assign_attributes(excluded: "0")
    assert reopened.save, reopened.errors.full_messages.to_sentence
    assert_equal [ false, false, false ], vest.reload.vest_parts.map(&:excluded)
  end

  # 31 withheld at 10 is 310 of pay held back; taxes of 300 leave 10 as cash.
  test "an excluded vest still moves the account's balance" do
    cash = %w[0 1].map do |excluded|
      account = @family.accounts.create!(name: "Plan #{excluded}", balance: 0, currency: "USD", accountable: Investment.new)
      assert vest_form(account: account, vested_qty: 100, units_withheld: 31, price: 10, excluded: excluded,
                       tax_lines: [ { name: "Federal", amount: 300 } ]).save
      Balance::ForwardCalculator.new(account).calculate.find { |balance| balance.date == Date.current }.cash_balance
    end

    assert_equal [ 10, 10 ], cash
  end

  test "the form offers one blank tax line, and none beside the lines a vest has" do
    assert_equal [ Trade::VestForm::TaxLine.new ], vest_form.tax_lines_for_form

    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 300 } ])
    form.save
    assert_equal [ "Federal" ], Trade::VestForm.for(form.entry.reload).tax_lines_for_form.map(&:name)
  end

  test "a price left empty is the security's close on the vest date, as the trade stores it" do
    day = 3.days.ago.to_date
    security = Security.create!(ticker: "VCLOSE", name: "Vest close")
    Security::Price.create!(security: security, date: day, price: BigDecimal("12.34"), currency: "USD")
    form = vest_form(vested_qty: 10, price: "", manual_ticker: "VCLOSE", date: day)

    assert form.save, form.errors.full_messages.to_sentence
    assert_equal BigDecimal("12.34"), form.entry.trade.price
    assert_equal(BigDecimal("-123.4"), Trade::VestForm.parts_of(form.entry).first.amount)
  end

  test "a price left empty with no close for the day, or one in another currency, must be entered" do
    day = Date.current
    security = Security.create!(ticker: "VEUR", name: "Vest euro")
    Security::Price.create!(security: security, date: day, price: 20, currency: "EUR")

    [ "NOCLOSE", "VEUR" ].each do |ticker|
      form = vest_form(vested_qty: 10, price: "", manual_ticker: ticker, date: day)
      assert_not form.save, ticker
      assert_includes form.errors[:base], I18n.t("vests.form.price_unknown"), ticker
    end
  end

  test "a vest takes the close stored in its own currency when the day has one in another as well" do
    day = 3.days.ago.to_date
    security = Security.create!(ticker: "VTWO", name: "Vest two currencies")
    Security::Price.create!(security: security, date: day, price: BigDecimal("12.34"), currency: "USD")
    Security::Price.create!(security: security, date: day, price: BigDecimal("11.5"), currency: "EUR")
    Security.any_instance.expects(:find_or_fetch_price).never

    # Whichever row a date-only read finds first, one of the two vests would miss its close.
    { "USD" => BigDecimal("12.34"), "EUR" => BigDecimal("11.5") }.each do |currency, close|
      form = vest_form(vested_qty: 10, price: "", manual_ticker: "VTWO", date: day, currency: currency)
      assert_equal close, form.vest_day_close, currency
      assert_equal close, form.vest_day_close(lookup_only: true), currency
    end
  end

  test "a provider's close for another day doesn't stand in for the vest day's" do
    day = Date.current
    security = Security.create!(ticker: "VWKND", name: "Vest weekend")
    friday = Struct.new(:date, :price, :currency).new(day - 2, BigDecimal("9"), "USD")
    Security.any_instance.stubs(:find_or_fetch_price).returns(friday)
    form = vest_form(vested_qty: 10, price: "", manual_ticker: "VWKND", date: day)

    assert_nil form.vest_day_close
    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.price_unknown")
  end

  test "a picked ticker new to Sure is priced at its close, and is saved only with the vest" do
    day = Date.current
    Security.stubs(:search_provider).returns([ Security.new(ticker: "VNEW", name: "Vest new", exchange_operating_mic: "XNAS", country_code: "US") ])
    picked = { vested_qty: 10, price: "", manual_ticker: nil, ticker: "VNEW|XNAS", date: day }
    records = [ "Security.count", "Security::Price.count", "Entry.count" ]

    Security.any_instance.stubs(:find_or_fetch_price).returns(nil)
    assert_no_difference records do
      form = vest_form(**picked)
      assert_not form.save
      assert_includes form.errors[:base], I18n.t("vests.form.price_unknown")
    end

    Security.any_instance.stubs(:find_or_fetch_price).returns(Security::Price.new(date: day, price: BigDecimal("12.5"), currency: "USD"))
    assert_no_difference records do
      assert_not vest_form(**picked, units_withheld: 11).save
    end
    form = vest_form(**picked)
    assert_difference "Security.count", 1 do
      assert form.save, form.errors.full_messages.to_sentence
    end
    assert_equal BigDecimal("12.5"), form.entry.trade.price
    assert_equal "VNEW", form.entry.trade.security.ticker
  end

  test "the close shown for a ticker picked under another price provider is the one a save uses" do
    day = 3.days.ago.to_date
    security = Security.create!(ticker: "VPROV", name: "Vest provider", exchange_operating_mic: "XNAS", price_provider: "twelve_data")
    Setting.stubs(:enabled_securities_providers).returns(%w[twelve_data yahoo_finance])
    { "twelve_data" => 12, "yahoo_finance" => 10 }.each do |name, close|
      price = Security::Price.new(date: day, price: close, currency: "USD")
      Security.stubs(:provider_for).with(name).returns(stub(fetch_security_price: Provider::Response.new(success?: true, data: price, error: nil)))
    end
    picked = { vested_qty: 100, price: "", manual_ticker: nil, ticker: "VPROV|XNAS|yahoo_finance", date: day }

    shown = vest_form(**picked).vest_day_close(lookup_only: true)
    assert_equal 10, shown
    assert_equal "twelve_data", security.reload.price_provider, "looking the close up changes no security"
    assert_empty security.prices

    at_once = vest_form(**picked)
    after_the_lookup = vest_form(**picked, price: shown)
    [ at_once, after_the_lookup ].each do |form|
      assert form.save, form.errors.full_messages.to_sentence
      assert_equal(-1000, Trade::VestForm.parts_of(form.entry).first.amount)
    end
    assert_equal "yahoo_finance", security.reload.price_provider
  end

  test "a price the importer carried forward to the vest day doesn't stand in for its close" do
    day = 3.days.ago.to_date
    security = Security.create!(ticker: "VCARRY", name: "Vest carried")
    Security::Price.create!(security: security, date: day, price: 9, currency: "USD")
    Security::Price.create!(security: security, date: day + 1, price: 9, currency: "USD", carried_forward: true)
    Security.any_instance.expects(:find_or_fetch_price).never
    form = vest_form(vested_qty: 10, price: "", manual_ticker: "VCARRY", date: day + 1)

    assert_nil form.vest_day_close
    assert_nil form.vest_day_close(lookup_only: true)
    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.price_unknown")
  end

  test "a carried-forward price stored while the close is looked up doesn't stand in for it" do
    day = Date.current
    security = Security.create!(ticker: "VRACE", name: "Vest race")
    carried = Security::Price.new(security: security, date: day, price: 9, currency: "USD", carried_forward: true)
    Security.any_instance.stubs(:find_or_fetch_price).returns(carried)

    assert_nil vest_form(price: "", manual_ticker: "VRACE", date: day).vest_day_close(lookup_only: true)
  end

  test "a close that isn't above zero is neither shown nor saved, stored or from a provider" do
    day = Date.current
    stored = Security.create!(ticker: "VSTORED", name: "Vest stored")
    Security::Price.create!(security: stored, date: day, price: -1, currency: "USD")
    Security.create!(ticker: "VQUOTED", name: "Vest quoted")
    quote = Security::Price.new(date: day, price: -1, currency: "USD")
    Security.any_instance.stubs(:price_data_provider).returns(stub(fetch_security_price: Provider::Response.new(success?: true, data: quote, error: nil)))

    %w[VSTORED VQUOTED].each do |ticker|
      form = vest_form(vested_qty: 10, price: "", manual_ticker: ticker, date: day)
      assert_nil form.vest_day_close(lookup_only: true), ticker
      assert_no_difference "Entry.count", ticker do
        assert_not form.save, ticker
      end
      assert_includes form.errors[:base], I18n.t("vests.form.price_unknown"), ticker
    end
  end

  test "looking a close up leaves an old exchange code for the save to update" do
    day = Date.current
    security = Security.create!(ticker: "VGER", name: "Vest Xetra", exchange_operating_mic: "XETR")
    security.update_column(:exchange_operating_mic, "GER") # a create saves the current code
    asked = []
    provider = Object.new
    provider.define_singleton_method(:fetch_security_price) do |exchange_operating_mic:, **|
      asked << exchange_operating_mic
      Provider::Response.new(success?: true, data: Security::Price.new(date: day, price: 12, currency: "USD"), error: nil)
    end
    Security.any_instance.stubs(:price_data_provider).returns(provider)
    picked = { vested_qty: 10, price: "", manual_ticker: nil, ticker: "VGER|XETR", date: day }

    assert_equal 12, vest_form(**picked).vest_day_close(lookup_only: true)
    assert_equal "GER", security.reload.exchange_operating_mic
    assert_equal [ "XETR" ], asked, "the close shown is the current exchange's"

    form = vest_form(**picked)
    assert form.save, form.errors.full_messages.to_sentence
    assert_equal security, form.entry.trade.security
    assert_equal "XETR", security.reload.exchange_operating_mic
  end

  test "a saved vest's price can't be cleared, so it isn't repriced at the close" do
    day = Date.current
    security = Security.create!(ticker: "VCLOSE", name: "Vest close")
    Security::Price.create!(security: security, date: day, price: 12, currency: "USD")
    form = vest_form(vested_qty: 10, price: 15, manual_ticker: "VCLOSE", date: day)
    assert form.save, form.errors.full_messages.to_sentence

    saved = Trade::VestForm.for(form.entry.reload)
    saved.assign_attributes(price: "")

    assert_not saved.save
    assert saved.errors.added?(:price, :blank)
    assert_not_includes saved.errors[:base], I18n.t("vests.form.price_unknown")
    assert_equal 15, form.entry.reload.trade.price
  end

  test "an entered price wins over the vest-day close" do
    day = Date.current
    security = Security.create!(ticker: "VCLOSE", name: "Vest close")
    Security::Price.create!(security: security, date: day, price: 12, currency: "USD")
    form = vest_form(vested_qty: 10, price: BigDecimal("12.75"), manual_ticker: "VCLOSE", date: day)

    assert form.save, form.errors.full_messages.to_sentence
    assert_equal BigDecimal("12.75"), form.entry.trade.price
  end

  test "more shares withheld than vested is refused" do
    form = vest_form(vested_qty: 30, units_withheld: 31, price: 10)

    assert_not form.save
    assert_includes form.errors[:base], I18n.t("vests.form.withheld_exceeds_vested")
  end

  test "a tax line needs an amount, and it cannot be negative" do
    missing = vest_form(vested_qty: 10, price: 25, tax_lines: [ { name: "Federal", amount: "" } ])
    assert_not missing.save
    assert_includes missing.errors[:base], I18n.t("vests.form.tax_amount_required")

    negative = vest_form(vested_qty: 10, price: 25, tax_lines: [ { name: "Federal", amount: -5 } ])
    assert_not negative.save
    assert_includes negative.errors[:base], I18n.t("vests.form.tax_amount_negative")
  end

  test "a tax amount must be a number, not just start with one" do
    %w[300oops NaN Infinity].each do |amount|
      form = vest_form(vested_qty: 10, price: 25, tax_lines: [ { amount: amount } ])

      assert_not form.save, amount
      assert_includes form.errors[:base], I18n.t("vests.form.tax_amount_required")
      assert_equal amount, form.tax_lines.first.amount_text, "kept as typed for the form shown again"
    end
    assert vest_form(vested_qty: 10, price: 25, tax_lines: [ { name: "Federal", amount: "0" } ]).save, "zero is an amount"
  end

  test "a vest's shares, income, and taxes can't be changed one at a time" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    vest = form.entry
    income, (tax, *) = Trade::VestForm.parts_of(vest)

    assert_not vest.update(entryable_attributes: { id: vest.entryable_id, qty: 80 })
    assert_not income.update(amount: -900)
    assert_not tax.update(date: 1.day.ago.to_date)
    # Reloaded so the refused amount or quantity above isn't what refuses these.
    assert_not income.reload.update(entryable_attributes: { id: income.entryable_id, investment_activity_label: "Other" })
    assert_not vest.reload.update(entryable_attributes: { id: vest.entryable_id, investment_activity_label: "Buy" })
    assert_not vest.trade.reload.update(fee: 5)
    assert_not vest.trade.reload.update(security: securities(:msft))
    assert income.reload.update(notes: "from the paystub"), "notes and other details stay editable"
  end

  test "rules and direct saves can't change a vest part's label, kind, exclusion, or transfer either" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    income, (tax, *) = Trade::VestForm.parts_of(form.entry)

    assert_not tax.transaction.update(investment_activity_label: "Fee"), "a transaction saved without its entry"
    assert_not tax.transaction.reload.enrich_attribute(:investment_activity_label, "Fee", source: "rule", ignore_locks: true)
    assert_not income.update(excluded: true)
    assert_not tax.transaction.reload.update(kind: "one_time"), "a kind outside the income statement"

    rule = rules(:one)
    Rule::Action.new(rule: rule, action_type: "set_investment_activity_label", value: "Fee")
                .apply(Transaction.where(id: tax.entryable_id), ignore_attribute_locks: true)
    Rule::Action.new(rule: rule, action_type: "set_as_transfer_or_payment", value: accounts(:depository).id)
                .apply(Transaction.where(id: [ income.entryable_id, tax.entryable_id ]))

    assert_equal Trade::VestForm::TAX_LABEL, tax.transaction.reload.investment_activity_label
    assert_nil income.transaction.reload.transfer
    assert_nil tax.transaction.transfer
  end

  test "the transfer rule still sets up the other transactions it matches" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    tax = Trade::VestForm.parts_of(form.entry).second.first
    other = @account.entries.create!(name: "Withdrawal", date: Date.current, amount: 50, currency: "USD", entryable: Transaction.new)

    Rule::Action.new(rule: rules(:one), action_type: "set_as_transfer_or_payment", value: accounts(:depository).id)
                .apply(Transaction.where(id: [ tax.entryable_id, other.entryable_id ]))

    assert other.transaction.reload.transfer.present?
  end

  test "two tax lines can't name the same entry" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 300 } ])
    form.save
    federal = Trade::VestForm.parts_of(form.entry).second.first

    reopened = Trade::VestForm.for(form.entry.reload)
    reopened.assign_attributes(tax_lines: [ { id: federal.id, name: "Federal", amount: 200 }, { id: federal.id, name: "State", amount: 100 } ])

    assert_not reopened.save
    assert_includes reopened.errors[:base], I18n.t("vests.form.tax_line_repeated")
    assert vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "A", amount: 200 }, { name: "B", amount: 100 } ]).save,
      "new lines without ids are fine"
  end

  test "an ordinary trade can't be relabelled as a vest, and a vest is only created on its screen" do
    bare_vest = @account.entries.new(name: "Vest", date: Date.current, amount: 100, currency: "USD",
                                     entryable: Trade.new(security: securities(:aapl), qty: 1, price: 100, currency: "USD", investment_activity_label: Trade::VEST_LABEL))
    assert_not bare_vest.save, "a vest with no income or taxes"

    sell = @account.entries.create!(name: "Sell", date: Date.current, amount: -100, currency: "USD",
                                    entryable: Trade.new(security: securities(:aapl), qty: -1, price: 100, currency: "USD", investment_activity_label: "Sell"))

    assert_not sell.update(entryable_attributes: { id: sell.entryable_id, investment_activity_label: Trade::VEST_LABEL })
    assert_not_includes Transaction::ACTIVITY_LABELS, Trade::VEST_LABEL, "no label menu offers it"
  end

  test "a vest's income and taxes can't be split or matched as transfers" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    income = Trade::VestForm.parts_of(form.entry).first
    outflow = accounts(:depository).entries.create!(name: "Pay", date: Date.current, amount: 1000, currency: "USD", entryable: Transaction.new)

    assert_not income.transaction.splittable?
    assert_not income.split_once!([ { name: "a", amount: -500 }, { name: "b", amount: -500 } ])

    transfer = Transfer.new(inflow_transaction: income.transaction, outflow_transaction: outflow.transaction)
    assert_not transfer.valid?
    assert_includes transfer.errors[:base], I18n.t("activerecord.errors.models.transfer.vest_part")
  end

  test "a vest's income or tax is deleted only with the vest, or as a line removed on its form" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 200 }, { name: "State", amount: 100 } ])
    form.save
    income, (federal, *) = Trade::VestForm.parts_of(form.entry)

    assert_no_difference -> { Entry.count } do
      error = assert_raises(Entry::VestPartDeletionError) { income.destroy_unless_split_part_transferred! }
      assert_equal I18n.t("activerecord.errors.models.entry.vest_part_deletion.income"), error.message
      error = assert_raises(Entry::VestPartDeletionError) { federal.destroy_unless_split_part_transferred! }
      assert_equal I18n.t("activerecord.errors.models.entry.vest_part_deletion.tax"), error.message
    end
  end

  # A bulk delete loads its rows before deleting them, so an import can link a
  # row to a vest in between.
  test "a part linked to a vest after it was loaded is still refused" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    income = Trade::VestForm.parts_of(form.entry).first
    Entry.where(id: income.id).update_all(vest_entry_id: nil)
    loaded_before_link = Entry.find(income.id)
    Entry.where(id: income.id).update_all(vest_entry_id: form.entry.id)

    assert_nil loaded_before_link.vest_entry_id
    assert_no_difference -> { Entry.count } do
      assert_raises(Entry::VestPartDeletionError) { loaded_before_link.destroy_unless_split_part_transferred! }
    end
    assert_equal form.entry.id, income.reload.vest_entry_id
  end

  test "auto-matching leaves a vest's income out" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    income = Trade::VestForm.parts_of(form.entry).first
    accounts(:depository).entries.create!(name: "Pay", date: Date.current, amount: 1000, currency: "USD", entryable: Transaction.new)

    @family.auto_match_transfers!

    assert_nil Transfer.find_by(inflow_transaction_id: income.entryable_id)
    assert_not_includes @family.transfer_match_candidates.map(&:inflow_transaction_id), income.entryable_id
  end

  # Transfer refuses a vest part as a leg, so only raw SQL makes one. Deleting
  # the vest then goes ahead as deleting any transfer leg does.
  test "deleting a vest takes a transfer on its income with it and keeps the other leg" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    income = Trade::VestForm.parts_of(form.entry).first
    outflow = accounts(:depository).entries.create!(name: "Pay", date: Date.current, amount: 1000, currency: "USD", entryable: Transaction.new)
    Transfer.new(inflow_transaction: income.transaction, outflow_transaction: outflow.transaction, status: "confirmed").save!(validate: false)

    assert_difference -> { Entry.count }, -3 do
      form.entry.destroy_unless_split_part_transferred!
    end
    assert_nil Transfer.find_by(outflow_transaction_id: outflow.entryable_id)
    assert Entry.exists?(outflow.id)
  end

  test "a vest's income or tax isn't deleted on its own, whatever the path" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    income = Trade::VestForm.parts_of(form.entry).first

    assert_not income.destroy
    assert_raises(ActiveRecord::RecordNotDestroyed) { income.reload.destroy! }
    assert_no_difference -> { Entry.count } do
      Entry.where(id: income.id).destroy_all
    end
  end

  test "a vest's tax isn't deleted through its transaction either, though its account takes it along" do
    account = @family.accounts.create!(name: "Vest Account", accountable: Investment.new, balance: 0, cash_balance: 0, currency: "USD")
    form = Trade::VestForm.new(account: account, date: Date.current, manual_ticker: "AAPL", vested_qty: 100, units_withheld: 30, price: 10)
    assert form.save, form.errors.full_messages.to_sentence
    tax = Trade::VestForm.parts_of(form.entry).second.first

    assert_no_difference [ "Entry.count", "Transaction.count" ] do
      assert_not tax.entryable.destroy
    end
    assert_difference -> { Entry.count }, -3 do
      account.destroy!
    end
  end

  test "a bulk date change leaves a vest and its parts, and still changes the other rows" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, date: 3.days.ago.to_date)
    form.save
    other = @account.entries.create!(name: "Coffee", date: 3.days.ago.to_date, amount: 5, currency: "USD", entryable: Transaction.new)

    Entry.where(id: [ form.entry.id, *form.entry.vest_parts.ids, other.id ]).bulk_update!({ date: 1.day.ago.to_date })

    assert_equal 1.day.ago.to_date, other.reload.date
    assert_equal [ 3.days.ago.to_date ], [ form.entry, *form.entry.vest_parts ].map { |entry| entry.reload.date }.uniq
  end

  test "a vest recorded in another currency than its account's keeps it when saved again" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    vest = form.entry
    [ vest, *vest.vest_parts ].each { |entry| entry.update_columns(currency: "EUR") }
    vest.trade.update_columns(currency: "EUR")

    assert Trade::VestForm.for(vest.reload).save
    assert_equal [ "EUR" ], [ vest.reload, *vest.vest_parts ].map(&:currency).uniq
    assert_equal "EUR", vest.trade.currency
  end

  test "a page opened while the tax was generated still edits that tax after another page typed over it" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    original = Trade::VestForm.parts_of(form.entry).second.first
    first = Trade::VestForm.for(Entry.find(form.entry.id))
    first.assign_attributes(tax_lines: [ { name: "Federal", category_id: @federal.id, amount: 280 } ])
    assert first.save, first.errors.full_messages.to_sentence

    second = Trade::VestForm.for(Entry.find(form.entry.id))
    second.assign_attributes(tax_lines: [ { name: "Federal", category_id: @federal.id, amount: 290 } ], generated_tax_id: original.id)
    assert second.save, second.errors.full_messages.to_sentence

    assert_equal [ [ original.id, 290 ] ], Trade::VestForm.parts_of(form.entry.reload).second.map { |tax| [ tax.id, tax.amount ] }
  end

  test "a vest's parts say, in the locale, that they change only with the vest" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    income = Trade::VestForm.parts_of(form.entry).first

    assert_not income.update(amount: -900)
    assert_includes income.errors[:base], I18n.t("activerecord.errors.models.entry.attributes.base.vest_part_edited_with_vest")
    assert_not income.entryable.update(kind: "one_time")
    assert_includes income.entryable.errors[:kind], I18n.t("activerecord.errors.messages.changes_only_with_vest")
  end

  test "deleting a vest deletes its income and taxes" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save

    assert_difference -> { @account.entries.count }, -3 do
      form.entry.destroy!
    end
  end

  test "deleting a vest locks its parts' transfers, then both parts' transactions, before any entry" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    assert form.save, form.errors.full_messages.to_sentence
    vest = Entry.find(form.entry.id)
    part_transaction_ids = vest.vest_parts.pluck(:entryable_id)

    locks = []
    record = ->(*, payload) { locks << payload if payload[:sql].include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
      assert_difference -> { @account.entries.count }, -3 do
        vest.destroy_unless_split_part_transferred!
      end
    end

    tables = locks.map { |payload| payload[:sql][/FROM "(\w+)"/, 1] }
    assert_equal %w[transfers transactions entries], tables.first(3), tables.join(", ")
    binds = locks.second[:type_casted_binds]
    binds = binds.call if binds.respond_to?(:call)
    assert_equal part_transaction_ids.sort, binds.sort, "both parts' transactions lock before the first entry"
  end

  test "a vest needs shares, a price, and an investment account" do
    assert_not vest_form(vested_qty: 0, price: 10).save
    assert_not vest_form(vested_qty: 10, price: "", manual_ticker: "NOCLOSE").save

    checking = Trade::VestForm.new(account: accounts(:depository), date: Date.current, manual_ticker: "AAPL", vested_qty: 10, price: 10)
    assert_not checking.save
    assert_includes checking.errors[:base], I18n.t("vests.form.investment_account_required")
  end

  test "nothing is saved when one of the entries fails" do
    Transaction.any_instance.stubs(:valid?).returns(false)
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)

    assert_no_difference -> { Entry.count } do
      assert_not form.save
    end
    assert form.errors[:base].any?
  end

  test "a refused vest leaves no new security behind" do
    Security.stubs(:search_provider).returns([])
    refused = {
      "by the form" => { price: "" },
      "by the entry" => { date: Date.new(1900, 3, 31) }
    }
    refused.each do |by, attrs|
      form = vest_form(manual_ticker: "ZZTYPO", vested_qty: 100, units_withheld: 30, price: 10, **attrs)
      assert_no_difference [ "Security.count", "Entry.count" ], "refused #{by}" do
        assert_not form.save
      end
      assert form.errors.any?
      assert_not form.persisted?
    end
  end

  test "a vest refused inside the caller's transaction leaves nothing behind" do
    Security.stubs(:search_provider).returns([])
    Transaction.any_instance.stubs(:valid?).returns(false)

    Entry.transaction do
      assert_no_difference [ "Security.count", "Entry.count" ] do
        assert_not vest_form(manual_ticker: "ZZTYPO", vested_qty: 100, units_withheld: 30, price: 10).save
      end
    end
  end

  test "a vest the form refuses doesn't look its ticker up" do
    Security::Resolver.expects(:from_form).never
    assert_not vest_form(manual_ticker: "ZZTYPO", vested_qty: 10, price: "").save
  end

  test "a vest needs a ticker, and one that can't be read is refused" do
    [ { manual_ticker: " " }, { manual_ticker: nil, ticker: "|XNAS" } ].each do |attrs|
      form = vest_form(vested_qty: 10, price: 10, **attrs)
      assert_no_difference [ "Security.count", "Entry.count" ] do
        assert_not form.save
      end
      assert_equal [ I18n.t("vests.form.security_required") ], form.errors[:base]
    end
  end

  test "a saved vest keeps the new security it added" do
    Security.stubs(:search_provider).returns([])
    assert_difference "Security.count", 1 do
      assert vest_form(manual_ticker: "ZZNEW", vested_qty: 100, units_withheld: 30, price: 10).save
    end
  end

  test "the vest's shares are internal to the returns, its income is money in and its taxes money out" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    classifier = Portfolio::FlowClassifier.new(scope_account_ids: [ @account.id ])
    income, tax = form.entry.vest_parts.sort_by(&:amount)

    assert_equal :internal, classifier.classify(form.entry)
    assert_equal :external_inflow, classifier.classify(income)
    assert_equal :external_outflow, classifier.classify(tax)
  end

  test "the cash flow counts the gross pay as income and each tax as spending in its category" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, income_category_id: @pay.id,
                     tax_lines: [ { name: "Federal", category_id: @federal.id, amount: 220 }, { name: "State", category_id: @state.id, amount: 80 } ])
    form.save
    statement = IncomeStatement.new(@family)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)

    income = statement.income_totals(period: period).category_totals.find { |ct| ct.category.id == @pay.id }
    expenses = statement.expense_totals(period: period).category_totals

    assert_equal 1000, income.total
    assert_equal 220, expenses.find { |ct| ct.category.id == @federal.id }.total
    assert_equal 80, expenses.find { |ct| ct.category.id == @state.id }.total
  end

  # The gross pay enters the account and the taxes leave it, so the investment
  # flows show the pay as contributed and the taxes as withdrawn, netting to
  # the value of the shares received.
  test "the investment totals count the gross pay as contributed and the taxes as withdrawn" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    statement = -> { InvestmentStatement.new(@family, user: users(:family_admin)).totals(period: period) }
    flows = -> { InvestmentFlowStatement.new(@family).period_totals(period: period) }
    statement_before = statement.call
    flows_before = flows.call

    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, tax_lines: [ { name: "Federal", amount: 300 } ])
    assert form.save, form.errors.full_messages.to_sentence

    statement_after = statement.call
    assert_equal 1000, (statement_after.contributions - statement_before.contributions).amount
    assert_equal 300, (statement_after.withdrawals - statement_before.withdrawals).amount

    flows_after = flows.call
    assert_equal 1000, (flows_after.contributions - flows_before.contributions).amount
    assert_equal 300, (flows_after.withdrawals - flows_before.withdrawals).amount
    assert_equal 700, (flows_after.net_flow - flows_before.net_flow).amount
  end

  test "saving schedules the fallback sync for just after midnight on the vest's date, in the family's zone" do
    @family.update!(timezone: "America/Los_Angeles")
    date = 1.week.from_now.to_date
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, date: date)

    assert form.save, form.errors.full_messages.to_sentence
    assert_enqueued_with(job: EntryScheduledSyncJob, args: [ form.entry.id, @account.id ],
                         at: date.in_time_zone("America/Los_Angeles") + 5.minutes)
  end

  # A running sync may have read the vest before the save changed it.
  test "a save during a sync has the account synced again once that sync is done" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    assert form.save, form.errors.full_messages.to_sentence
    running = @account.sync_later
    running.start!

    reopened = Trade::VestForm.for(form.entry.reload)
    reopened.price = 12
    assert reopened.save, reopened.errors.full_messages.to_sentence

    assert running.reload.full_resync_requested
  end

  test "saving an existing vest locks it and its parts first, in a bulk edit's order, so overlapping saves queue up" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save
    vest = form.entry.reload

    reopened = Trade::VestForm.for(vest)
    Entry.expects(:lock_for_bulk_update!).with([ vest.id, *vest.vest_parts.ids ]).returns([])

    assert reopened.save, reopened.errors.full_messages.to_sentence
  end

  test "the lot costs the price the shares vested at" do
    # A ticker the account holds no other shares of, so nothing averages in.
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, manual_ticker: "VESTONLY")
    form.save

    holding = Holding::ForwardCalculator.new(@account).calculate
      .find { |h| h.security_id == form.entry.trade.security_id && h.date == Date.current }

    assert_equal 10, holding.cost_basis
  end

  # A EUR account and a statement in USD, the stock's currency, at 0.90.
  test "a new vest is recorded in the currency picked for its price, and its lot converts at the day's rate" do
    @account.update!(currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, currency: "USD", manual_ticker: "VESTONLY")

    assert form.save, form.errors.full_messages.to_sentence

    vest = form.entry
    assert_equal [ "USD" ], [ vest, *vest.vest_parts ].map(&:currency).uniq
    assert_equal "USD", vest.trade.currency
    assert_equal [ -1000, 300 ], vest.vest_parts.map(&:amount).sort
    holding = Holding::ForwardCalculator.new(@account).calculate
      .find { |h| h.security_id == vest.trade.security_id && h.date == Date.current }
    assert_equal 9, holding.cost_basis
  end

  test "a new vest's sale for taxes is in the currency picked for its price" do
    @account.update!(currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)
    form = vest_form(vested_qty: 100, price: 10, currency: "USD", manual_ticker: "VESTONLY",
                     sold_qty: 30, sold_price: 10.5, sold_fee: 5)

    assert form.save, form.errors.full_messages.to_sentence

    _income, taxes, sale = Trade::VestForm.parts_of(form.entry)
    assert_equal [ "USD" ], [ sale, sale.trade, *taxes ].map(&:currency).uniq
    assert_equal 10.5, sale.trade.price
    assert_equal 5, sale.trade.fee
    assert_equal(-310, sale.amount)
  end

  test "a currency the picker doesn't offer leaves a new vest in its account's currency" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, currency: "NOPE")

    assert form.save, form.errors.full_messages.to_sentence
    assert_equal [ @account.currency ], [ form.entry, *form.entry.vest_parts ].map(&:currency).uniq
  end

  test "a saved vest keeps its currency whatever currency is sent" do
    form = vest_form(vested_qty: 100, units_withheld: 30, price: 10)
    form.save

    reopened = Trade::VestForm.for(form.entry.reload)
    reopened.assign_attributes(currency: "EUR")
    assert reopened.save, reopened.errors.full_messages.to_sentence
    assert_equal [ "USD" ], [ form.entry.reload, *form.entry.vest_parts ].map(&:currency).uniq
  end

  test "a number that isn't finite is refused as not a number" do
    %w[Infinity -Infinity NaN].product(%i[vested_qty units_withheld price sold_qty sold_price sold_fee]).each do |value, field|
      form = vest_form(vested_qty: 100, units_withheld: 30, price: 10, sold_qty: 20, sold_price: 10, sold_fee: 1, field => value)

      assert_no_difference -> { @account.entries.count } do
        assert_not form.save, "#{field} = #{value}"
      end
      assert form.errors.of_kind?(field, :not_a_number), "#{field} = #{value}: #{form.errors.full_messages.to_sentence}"
    end
  end

  private
    def vest_form(**attrs)
      Trade::VestForm.new(**{ account: @account, date: Date.current, manual_ticker: "AAPL" }.merge(attrs))
    end
end
