require "sidekiq/api"

# Read health from the web process so an unavailable worker can be detected.
# An unavailable broker fails open for advisory UI checks.
class BackgroundJobHealth
  # Syncs and imports run here; chat runs on the interactive lane's queue.
  CRITICAL_QUEUE = "high_priority".freeze
  CHAT_QUEUE = Ai::Routes.queue_for(:chat)
  LATENCY_WARN_SECONDS = 60

  CACHE_KEY = "background_job_health".freeze
  CACHE_TTL = 15.seconds

  class << self
    def current
      Rails.cache.fetch([ CACHE_KEY, Rails.configuration.active_job.queue_adapter ], expires_in: CACHE_TTL) { compute }
    rescue => e
      Rails.logger.warn("BackgroundJobHealth check failed: #{e.class}: #{e.message}")
      fail_open
    end

    def healthy?
      current[:healthy]
    end

    def snapshot
      current
    end

    # The gate of an AI endpoint's local model host, as its worker last published it
    # (Ai::Gate::State), or nil: a cloud endpoint, or a host no worker's gate is in use for.
    def model_gate(endpoint)
      Ai::Gate::State.read(Ai::Sequencer.host_key(endpoint)) if endpoint&.local?
    rescue => e
      Rails.logger.warn("BackgroundJobHealth model gate check failed: #{e.class}: #{e.message}")
      nil
    end

    # Whether a reply's job still waits in the chat queue, which a worker polls: it's in line, not lost.
    def reply_queued?(assistant_message)
      return false unless current[:polls_chat_queue] == true
      return SolidQueueHealth.reply_queued?(assistant_message) if Sure.solid_queue?

      Sidekiq::Queue.new(CHAT_QUEUE).any? { _1.args.to_s.include?(assistant_message.id) }
    rescue => e
      Rails.logger.warn("BackgroundJobHealth reply check failed: #{e.class}: #{e.message}")
      false
    end

    def summary
      h = current
      "workers=#{h[:workers].inspect} polls_#{CRITICAL_QUEUE}=#{h[:polls_critical_queue].inspect} polls_#{CHAT_QUEUE}=#{h[:polls_chat_queue].inspect} latency=#{h[:latency].inspect}s"
    end

    private
      def compute
        if Sure.solid_queue?
          processes = SolidQueueHealth.workers.to_a
          polled_queues = SolidQueueHealth.polled_queues(processes)
          polls_critical = SolidQueueHealth.polls?(CRITICAL_QUEUE, polled_queues)
          polls_chat = SolidQueueHealth.polls?(CHAT_QUEUE, polled_queues)
          latency = SolidQueue::Queue.new(CRITICAL_QUEUE).latency
        else
          processes = Sidekiq::ProcessSet.new
          polled_queues = processes.flat_map { |p| Array(p["queues"]) }
          polls_critical = polled_queues.intersect?([ "*", CRITICAL_QUEUE ])
          polls_chat = polled_queues.intersect?([ "*", CHAT_QUEUE ])
          latency = Sidekiq::Queue.new(CRITICAL_QUEUE).latency
        end
        workers = processes.size

        {
          healthy: workers.positive? && polls_critical && polls_chat && latency < LATENCY_WARN_SECONDS,
          workers: workers,
          polls_critical_queue: polls_critical,
          polls_chat_queue: polls_chat,
          latency: latency.round(1),
          checked_at: Time.current
        }
      end

      def fail_open
        { healthy: true, workers: nil, polls_critical_queue: nil, polls_chat_queue: nil, latency: nil, checked_at: Time.current, error: true }
      end
  end
end
