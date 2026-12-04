module Zakat
  module Madhhab
    REGISTRY = { "hanafi" => "Zakat::Madhhab::Hanafi" }.freeze

    def self.available = REGISTRY.keys

    def self.for(key)
      class_name = REGISTRY.fetch(key.to_s) { raise ArgumentError, "Unknown madhhab: #{key}" }
      class_name.constantize.new
    end
  end
end
