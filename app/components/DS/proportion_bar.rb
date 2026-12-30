# A bar split into coloured shares, with a legend naming each and its
# percentage. Segments respond to name, weight (0-100) and color.
class DS::ProportionBar < DesignSystemComponent
  attr_reader :segments

  def initialize(segments:)
    @segments = segments
  end
end
