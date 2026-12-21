class AutoMatchTransfersJob < ApplicationJob
  queue_as :medium_priority

  def perform(family)
    family.auto_match_transfers!
    # As in Family::Syncer, which leaves both to this job when they fail there.
    family.auto_match_refunds!
  end
end
