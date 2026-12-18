# A Sidekiq process that runs the AI capsules, as its Sidekiq labels describe it. Each worker labels
# itself once, at startup (config/initializers/sidekiq.rb): the AI configuration it loaded, its AI
# threads and its tracing mode. Sidekiq publishes a process's labels with its heartbeat and drops
# them when it stops, so this list never holds a worker that's gone.
Ai::Health::Worker = Data.define(:identity, :source, :digest, :threads, :tracing) do
  def self.identity = "#{Socket.gethostname}:#{Process.pid}"

  # `loaded` is what this process loaded ({ source:, digest: }, Ai::ConfigFile.boot!): the tables
  # hold only the last load, so two workers given different files could never be told apart there.
  def self.labels(loaded:, threads:, tracing: Ai::Instrumentation.mode)
    { source: loaded[:source], digest: loaded[:digest], threads:, tracing: }.compact.map { |key, value| "ai_#{key}=#{value}" }
  end

  # Every live AI worker. Empty when Redis can't be read.
  def self.all
    Sidekiq::ProcessSet.new(false).filter_map { |process| from_labels(process.identity, process.labels) }.sort_by(&:identity)
  rescue StandardError => error
    Rails.logger.warn("[Ai::Health::Worker] couldn't read the Sidekiq processes: #{error.class}")
    []
  end

  def self.from_labels(identity, labels)
    values = labels.filter_map { _1.match(/\Aai_(\w+)=(.*)\z/)&.captures }.to_h
    return if values.empty?

    new(identity:, source: values["source"], digest: values["digest"], threads: values["threads"].to_i, tracing: values["tracing"])
  end

  # Sidekiq's identity is hostname:pid:nonce; a check report names only the first two.
  def name = identity.split(":").first(2).join(":")
end
