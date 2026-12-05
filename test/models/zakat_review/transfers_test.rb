require "test_helper"

class ZakatReview::TransfersTest < ActiveSupport::TestCase
  setup do
    @date = Date.new(2024, 6, 1)
    @source = accounts(:depository)
    @destination = accounts(:connected)
    @debit = entries(:transfer_out)
    @credit = entries(:transfer_in)
    @debit.update_columns(account_id: @source.id, date: @date - 1, amount: 700)
    @credit.update_columns(account_id: @destination.id, date: @date + 1, amount: -700)
    @match = transfers(:one)
    @match.update_columns(status: "confirmed")
    @answers = [ @source, @destination ].to_h { |account| [ account.id, { "kind" => "cash", "share" => "100" } ] }
  end

  test "restores an outbound amount until the deposit posts" do
    assert_equal 700, transfers_on(@date).adjustments[@source.id]
    assert_empty transfers_on(@date + 1).adjustments
  end

  test "counts cash in transit to a selected brokerage account once" do
    brokerage = accounts(:investment)
    @credit.update_column(:account_id, brokerage.id)
    @answers[brokerage.id] = @answers.delete(@destination.id)
    @destination = brokerage

    assert_equal({ @source.id => 700 }, transfers_on(@date).adjustments)
    assert_empty transfers_on(@date + 1).adjustments
  end

  test "removes a duplicate when the credit appears first" do
    @debit.update_column(:date, @date + 1)
    @credit.update_column(:date, @date - 1)
    assert_equal(-700, transfers_on(@date).adjustments[@destination.id])
  end

  test "flags pending matches and different shares without guessing" do
    @match.update_column(:status, "pending")
    assert_predicate transfers_on(@date), :uncertain?
    @match.update_column(:status, "confirmed")
    @answers[@source.id]["share"] = "50"
    assert_predicate transfers_on(@date), :uncertain?
    assert_empty transfers_on(@date).adjustments
  end

  private
    def transfers_on(date)
      ZakatReview::Transfers.new(date, [ @source, @destination ], @answers)
    end
end
