# What one check found (Ai::Health::Probe, Ai::Health::DocumentStore): passing or failing, why it
# failed as a code the health page puts in words, and how long it took.
Ai::Health::Result = Data.define(:status, :failure_code, :http_status, :latency_ms) do
  def initialize(status:, failure_code: nil, http_status: nil, latency_ms: nil)
    super(status: status.to_sym, failure_code: failure_code&.to_sym, http_status:, latency_ms:)
  end

  def self.from_json(json) = new(**json.symbolize_keys)

  def passing? = status == :passing
  # A model answered, if not the one asked for (Ai::Error::OtherModel).
  def answered? = passing? || failure_code == :other_model

  def failing? = status == :failing
end
