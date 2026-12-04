require "minitest/autorun"
require_relative "../../../app/services/zakat/hawl_calculator"
require_relative "../../../app/services/zakat/hawl_transfer_review"

class ZakatHawlTransferReviewTest < Minitest::Test
  Entry = Struct.new(:entryable_id, :entryable, :account_id, :date, :currency, :amount)
  Transaction = Struct.new(:entry, :pending, :transfer_kind) do
    def pending? = pending
    def transfer? = transfer_kind
  end
  Transfer = Struct.new(:inflow_transaction, :outflow_transaction, :confirmed) do
    def confirmed? = confirmed
  end

  def setup
    @date = Date.new(2026, 1, 1)
    @deposit = Entry.new(1, nil, "checking", @date, "ILS", -1000)
    @debit = Entry.new(2, nil, "savings", @date, "ILS", 1000)
    @deposit.entryable = Transaction.new(@deposit, false, true)
    @debit.entryable = Transaction.new(@debit, false, true)
    @transfer = Transfer.new(@deposit.entryable, @debit.entryable, true)
    @shares = { "checking" => 1, "savings" => 1 }
  end

  def test_confirmed_internal_transfer_does_not_create_new_wealth
    day = annotate.first
    assert_equal :none, day.acquisition
    assert_equal 40_000, day.wealth
  end

  def test_verified_new_money_remains_independent
    @deposit.entryable.transfer_kind = false
    assert_equal :independent, annotate(links: {}, acquisition: :independent, entries: [ @deposit ]).first.acquisition
    assert_equal :unknown, annotate(links: {}, entries: [ @deposit ]).first.acquisition
  end

  def test_pending_transfer_and_unmatched_transfer_remain_uncertain
    @transfer.confirmed = false
    assert_equal :uncertain_transfer, annotate.first.acquisition
    assert_equal :uncertain_transfer, annotate(links: {}).first.acquisition
  end

  def test_different_dates_or_ownership_require_review
    @debit.date = @date - 1
    assert_equal :uncertain_transfer, annotate.first.acquisition
    @debit.date = @date
    @shares.delete("savings")
    assert_equal :uncertain_transfer, annotate.first.acquisition
  end

  def test_missing_daily_balance_stays_missing
    assert_nil annotate(wealth: nil).first.wealth
  end

  private

    def annotate(links: { 1 => [ @transfer ], 2 => [ @transfer ] }, acquisition: :none, wealth: 40_000, entries: [ @deposit, @debit ])
      review = Zakat::HawlTransferReview.new(entries: entries, transfers: links,
        eligible_share: ->(entry) { @shares[entry.account_id] })
      review.annotate([ Zakat::HawlCalculator::Observation.new(date: @date, wealth: wealth, nisab: 30_600,
        acquisition: acquisition) ])
    end
end
