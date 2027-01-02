require "test_helper"

class AutoMatchTransfersJobTest < ActiveJob::TestCase
  test "matches transfers, then refunds, for the given family" do
    family = families(:empty)
    order = sequence("matching")
    family.expects(:auto_match_transfers!).once.in_sequence(order)
    family.expects(:auto_match_refunds!).once.in_sequence(order)

    AutoMatchTransfersJob.perform_now(family)
  end
end
