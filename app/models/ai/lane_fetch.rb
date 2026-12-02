require "sidekiq/fetch"

# Sidekiq's fetch for every capsule (through ChatReservation::Fetch). The ai capsule's queues weigh
# the same in config/sidekiq.yml, so Sidekiq takes them in random order and prompt and background
# work take turns. An install with few families and a local model can turn on
# Setting.ai_prompt_before_background: the AI queues are then taken in lane order (interactive,
# prompt, background, each lane's own queue before its legacy one), so background work waits while
# prompt work is queued. Sidekiq builds the queue list on every fetch, so the setting applies
# without a restart.
class Ai::LaneFetch < Sidekiq::BasicFetch
  LANES = Ai::Routes::QUEUES.keys.freeze

  def queues_cmd
    queues = super
    ai, others = queues.partition { lane_rank(_1) }
    return queues unless ai.many? && Setting.ai_prompt_before_background

    ai.sort_by { lane_rank(_1) } + others
  end

  private
    # [lane, legacy?] for an AI queue's "queue:name", or nil for any other queue.
    def lane_rank(queue)
      name = queue.delete_prefix("queue:")
      lane = Ai::Routes.lane_for_queue(name)
      [ LANES.index(lane), Ai::Routes::QUEUES.value?(name) ? 0 : 1 ] if lane
    end
end
