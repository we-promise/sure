require "test_helper"

class Demo::ZakatGeneratorTest < ActiveSupport::TestCase
  test "sample Zakat payments agree with the ledger and repeat by seed" do
    savings = accounts(:depository)
    family = savings.family
    other_count = ZakatPayment.where.not(family: family).count
    original_ids = family.zakat_payments.ids
    travel_to(Time.utc(2026, 12, 4, 12)) do
      generator = Demo::ZakatGenerator.new(savings, seed: 42)
      payments = generator.generate!
      expected = payments.map { |p| [ p.paid_on, p.amount, p.currency ] }
      category = family.categories.find_by!(name: "Zakat")
      entries = savings.entries.transactions.where(entryable_id: Transaction.where(category: category).select(:id))
      assert_equal 3, expected.size
      assert_equal expected, entries.order(:date).pluck(:date, :amount, :currency)
      assert payments.all? { |p| p.amount.positive? && p.paid_on.between?(p.hawl_due_date, Date.current) }
      assert_equal [ 1, 2 ], payments.group_by(&:hawl_due_date).values.map(&:size)

      assert_equal expected, generator.generate!.map { |p| [ p.paid_on, p.amount, p.currency ] }
      assert_equal 3, entries.count
      assert_equal (original_ids + payments.map(&:id)).sort, family.zakat_payments.ids.sort
      assert_equal other_count, ZakatPayment.where.not(family: family).count

      alternative = Demo::ZakatGenerator.new(savings, seed: 43).generate!
      assert_not_equal expected, alternative.map { |p| [ p.paid_on, p.amount, p.currency ] }
    end
  end
end
