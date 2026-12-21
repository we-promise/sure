class AutoMatchRefundsJob < ApplicationJob
  queue_as :medium_priority

  def perform(family)
    family.auto_match_refunds!
  end
end
