# Kept for one release so jobs queued before the upgrade still run: merchant enhancement is an
# Ai::GenerationRun now, over every merchant not yet enhanced, so a batch's merchant_ids aren't needed.
class EnhanceProviderMerchantsJob < ApplicationJob
  queue_as Ai::Routes::QUEUES.fetch(:background)

  # main's lock is still set when its job arrives: the controller wrote it before queuing the first
  # job, and that job replaced it with the number of batch jobs it queued. That lock is cleared so
  # the run can start. A lock a run started here holds is kept, so the later batch jobs find their
  # merchants already in that run.
  def perform(family, merchant_ids: nil)
    key = ProviderMerchant::Enhancer.lock_key(family)
    Rails.cache.delete(key) if merchant_ids.nil? || main_batch_count?(Rails.cache.read(key, raw: true))

    ProviderMerchant::Enhancer.enhance_later(family)
  end

  private
    def main_batch_count?(value) = value.to_s.match?(/\A\d+\z/)
end
