# How often a feature's comparison model agreed with the model in use over the last month, across
# households, by how sure the answer was: at what confidence a cheaper model could take over.
# Counts only, so it names no household and no transaction.
module Ai::Health::Agreement
  WINDOW = 30.days
  # Each band's lowest confidence.
  BANDS = [ 0.0, 0.5, 0.7, 0.9 ].freeze

  Row = Data.define(:feature, :primary, :shadow, :band, :count, :agreed) do
    def percent = (agreed * 100.0 / count).round

    # The band's highest confidence, nil for the top band.
    def ceiling = band && BANDS[BANDS.index(band) + 1]
  end

  module_function

  # The comparison model's confidence, else the other's; a nil band when neither gave one.
  def rows
    confidence = "COALESCE(shadow_confidence, primary_confidence)"
    band = "CASE WHEN #{confidence} IS NULL THEN NULL #{BANDS.reverse.map { "WHEN #{confidence} >= #{_1} THEN #{_1}" }.join(" ")} END"
    Ai::Comparison.where(created_at: WINDOW.ago..)
                  .group(:feature, :primary_route, :shadow_route, Arel.sql(band))
                  .order(:feature, :primary_route, :shadow_route, Arel.sql("#{band} NULLS FIRST"))
                  .pluck(:feature, :primary_route, :shadow_route, *[ band, "COUNT(*)", "COUNT(*) FILTER (WHERE agreed)" ].map { Arel.sql(_1) })
                  .map { |feature, primary, shadow, floor, *counts| Row.new(feature, label(primary), label(shadow), floor&.to_f, *counts) }
  end

  # A route's overrides too: the same model can be compared with itself under another prompt.
  def label(route)
    name = route.values_at("endpoint", "model").compact.join("/")
    [ name, *route.values_at("prompt", "json_mode", "reasoning_effort").compact ].join(" · ")
  end
end
