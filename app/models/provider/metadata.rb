class Provider
  module Metadata
    # Account providers declare theirs on their adapter (declares_connection metadata:).
    # Property valuation (AVM) providers value a property rather than link accounts,
    # so they have no connection of their own.
    UNDECLARED = {
      rentcast:       { region: "US",      kinds: %w[Property],        maturity: :beta,   logo_text: "RC", logo_color: "#2563eb", domain: "rentcast.io", name: "RentCast" },
      realie:         { region: "US",      kinds: %w[Property],        maturity: :beta,   logo_text: "RE", logo_color: "#0d9488", domain: "realie.ai" },
      chimnie:        { region: "UK",      kinds: %w[Property],        maturity: :beta,   logo_text: "CH", logo_color: "#db2777", domain: "chimnie.com" }
    }.freeze

    REGISTRY = Provider::Factory.metadata_declarations
      .to_h { |metadata| [ metadata[:key].to_sym, metadata.except(:key) ] }
      .merge(UNDECLARED)
      .freeze

    def self.for(provider_key)
      REGISTRY[provider_key.to_sym] || { logo_text: provider_key.to_s.first(2).upcase, logo_color: nil }
    end
  end
end
