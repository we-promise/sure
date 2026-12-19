class SolidQueueHealth
  def self.workers
    SolidQueue::Process.where(kind: "Worker", last_heartbeat_at: SolidQueue.process_alive_threshold.ago..)
  end

  def self.polled_queues(processes = workers)
    processes.flat_map { |worker| worker.metadata.fetch("queues").split(",") }.uniq
  end

  def self.polls?(queue, selectors)
    selectors.any? { |selector| selector == "*" || selector == queue || (selector.end_with?("*") && queue.start_with?(selector.delete_suffix("*"))) }
  end

  def self.reply_queued?(message)
    reference = { "_aj_globalid" => message.to_global_id.to_s }
    chats = SolidQueue::Job.where(queue_name: BackgroundJobHealth::CHAT_QUEUE, class_name: "AssistantResponseJob")
    chats.where(id: SolidQueue::ReadyExecution.select(:job_id))
      .or(chats.where(id: SolidQueue::BlockedExecution.select(:job_id)))
      .find_each(batch_size: 100).any? { |job| job.arguments.fetch("arguments").include?(reference) }
  end

  def self.counts
    {
      workers: workers.count,
      ready: SolidQueue::ReadyExecution.count,
      claimed: SolidQueue::ClaimedExecution.count,
      scheduled: SolidQueue::ScheduledExecution.count,
      failed: SolidQueue::FailedExecution.count
    }
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.warn("Solid Queue status unavailable: #{e.class}")
    nil
  end
end
