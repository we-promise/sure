# A single-value linear progress/gauge bar, decoupled from any domain model.
#
# The track and fill share the design system's tone tokens and accessible
# markup. Pass `role: "meter"` for a gauge (utilisation, capacity) and keep the
# default `"progressbar"` for completion. Only renders a fill when positive;
# the percentage is clamped to 0..100 for the bar and its aria value.
#
#   <%= render DS::ProgressBar.new(percent: 82, tone: :warning, role: "meter", label: "Credit limit used") %>
class DS::ProgressBar < DesignSystemComponent
  TRACK_COLOR = "var(--color-surface-inset)"
  TONES = {
    success: "var(--color-success)",
    warning: "var(--color-warning)",
    destructive: "var(--color-destructive)",
    neutral: "var(--utility-bg-subdued)"
  }.freeze

  attr_reader :tone, :label, :role, :opts

  def initialize(percent:, tone: :neutral, label: nil, role: "progressbar", **opts)
    @percent = percent
    @tone = TONES.key?(tone.to_s.to_sym) ? tone.to_s.to_sym : :neutral
    @label = label
    @role = role
    @opts = opts
  end

  def clamped_percent
    @clamped_percent ||= begin
      value = @percent.to_d
      [ [ value, BigDecimal("0") ].max, BigDecimal("100") ].min
    end
  end

  def aria_percent
    clamped_percent.floor
  end

  def fill_width
    percent = clamped_percent
    return percent.to_i.to_s if percent == percent.truncate

    percent.to_s("F").sub(/0+\z/, "").sub(/\.\z/, "")
  end

  def fill_color
    TONES.fetch(tone)
  end

  def bar_aria
    return {} if label.blank?

    { role: role, aria: { valuenow: aria_percent, valuemin: 0, valuemax: 100, label: label } }
  end
end
